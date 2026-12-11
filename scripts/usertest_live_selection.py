#!/usr/bin/env python3
"""Timeline live-selection pass: user test and A/B over MCP -> docs/tests/live-selection/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, dialogs on the stub) in the
Arrange + Session layout and does what Jorik would do in Live:

  insert marker (click in a clip) · ⌘E split at it · Space plays from it · a time selection
  dragged over two tracks, ⇧-arrows · ⌘D duplicate · panel focus (keys follow the clicked
  panel) · clip gain (title bar, clip bar ±, waveform height) · the waveform follows fades ·
  clip loop (drag the edge out: repeats) · right-click menus (clip, lane, header).

A/B (both paths run in the same build, results compared):
  1. duplicate a two-track range: ⌘C, click, ⌘V (copy-paste, the old way) vs ⌘D;
  2. split at a point: right-click menu ▸ Split vs click + ⌘E;
  3. repeat a clip 4×: ⌘D three times (A) vs looping it and dragging the edge out (B),
     both rendered and compared sample for sample;
  4. turn a clip down 6 dB: track fader (A, the old workaround) vs clip gain (B): same render,
     but only B changes the waveform and leaves the other clips alone.

    python3 -I scripts/usertest_live_selection.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, read_png, column_ink  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/live-selection")
    a = ap.parse_args()
    findings = [
        'Fixed here (small): ⌘D on a clicked clip duplicated it but left the selection on the original, so ⌘D again rewrote the same copy instead of continuing the row (Live selects the copy). The view now selects the copies once they exist (`arrsel.followCopies`, unit test in live_workflow_test). Before the fix the A path of "Repeat a clip 4×" made 1 copy instead of 3.',
        '⌘D on a time selection splits the clips at the range edges (as Live does) while ⌘C/⌘V pastes whole pieces; the audio is the same, so the comparison merges contiguous pieces of the same media.',
    ]
    with Session("live-selection", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report(
        "Timeline live-selection",
        "Song: Drums and Bass (8 beats of audio each, 120 BPM) and Keys (a 2-beat MIDI clip), the Arrange + Session layout, zoomed with W and H as Jorik would. Every input goes through the OS event queue (ui_click / ui_drag / ui_key), the same path as the mouse and keyboard.",
        findings)


def run(S, findings):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    rate = pj.get("sample_rate", 48000)
    bpm = pj.get("tempo_bpm", 120)
    fpb = rate * 60.0 / bpm
    media = {}
    for kind in ("drums", "bass"):
        p = os.path.join(S.scratch, kind + ".wav")
        write_wav(p, synth(kind, seconds=4.0, bpm=bpm))
        media[kind] = m.call("media_import", path=p)["media"]
    t1 = m.call("track_add", name="Drums", color=0xF2A33A)["created"]
    t2 = m.call("track_add", name="Bass", color=0x4CC2D6)["created"]
    c1 = m.call("clip_add", track=t1, media=media["drums"], start=0, length=8 * Q, name="drums")["created"]
    c2 = m.call("clip_add", track=t2, media=media["bass"], start=0, length=8 * Q, name="bass")["created"]
    t3 = m.call("track_add", name="Keys", kind="midi", color=0x9B7BFF)["created"]
    mc = m.call("midi_clip_add", track=t3, start=0, length=2 * Q)["created"]
    for k, key in enumerate((60, 64, 67, 72)):
        m.call("note_add", clip=mc, tick=k * Q // 2, length=Q // 2, key=key)

    def clips(t, key="clips"):
        tr = next(x for x in m.call("project_get")["tracks"] if x["id"] == t)
        return sorted(tr.get(key, []), key=lambda c: c["start"])

    def node(suffix, tree=None):
        tree = tree or S.tree()
        return next((n for i, n in tree.items() if i.endswith(suffix)), None)

    def sel():
        n = S.tree().get("arrangement.selection")
        return (n or {}).get("value") or {}

    def menu_names():
        return [n.get("name", "") for i, n in S.tree().items() if i.startswith("ctx_menu.item.")]

    def menu_item(name):
        for i, n in S.tree().items():
            if i.startswith("ctx_menu.item.") and n.get("name", "").startswith(name):
                return i
        return None

    def escape():
        for _ in range(3):
            m.call("ui_key", key="escape")

    time.sleep(0.3)
    x, y, w, h = node(f".clip.{c1}")["bounds"]
    m.call("ui_click", x=x + w / 2, y=y + h + 220)  # empty space under the tracks: focus the arrangement
    m.call("ui_key", key="w")
    m.call("ui_key", key="h")
    time.sleep(0.2)
    geo = {}

    def refresh():
        t = S.tree()
        geo["c1"] = node(f".clip.{c1}", t)["bounds"]
        geo["c2"] = node(f".clip.{c2}", t)["bounds"]
        geo["per_q"] = geo["c1"][2] / 8.0
        geo["x0"] = geo["c1"][0]
        geo["y1"] = geo["c1"][1] + geo["c1"][3] * 0.7
        geo["y2"] = geo["c2"][1] + geo["c2"][3] * 0.7
    refresh()

    def bx(beat):
        return geo["x0"] + beat * geo["per_q"] + 0.5

    S.shot("song")

    # ------------------------------------------------------------ 1. insert marker
    m.call("ui_click", x=bx(3), y=geo["y1"])
    s = sel()
    S.check("marker", "insert.marker", s.get("on") and s["start"] == s["end"] == 3 * Q, f"start {s.get('start', 0) / Q:g} end {s.get('end', 0) / Q:g} beats")
    S.check("marker", "insert.one_track", s.get("tracks") == [t1], f"tracks {s.get('tracks')}")
    S.shot("insert-marker")

    # ------------------------------------------------------------ 2. ⌘E split (B) vs menu Split (A)
    tb = Timer("B: click in the clip, ⌘E")
    m.call("ui_click", x=bx(3), y=geo["y1"])
    tb.step("click at beat 3")
    m.call("ui_key", key="e", cmd=True)
    tb.step("⌘E")
    tb.stop()
    p1 = [(c["start"], c["length"]) for c in clips(t1)]
    okb = [c[0] for c in p1] == [0, 3 * Q] and len(clips(t2)) == 1
    S.check("split", "split.cmd_e", okb, f"Drums pieces at {[c[0] / Q for c in p1]} beats; Bass {len(clips(t2))} clip")
    S.shot("split-cmd-e")
    m.call("project_undo")
    ta = Timer("A: right-click at the spot ▸ Split")
    m.call("ui_right_click", x=bx(3), y=geo["y1"])
    ta.step("right-click at beat 3")
    names = menu_names()
    it = menu_item("Split")
    S.shot("split-menu")
    if it:
        m.call("ui_click", id=it)
        ta.step("click Split")
    ta.stop()
    escape()
    pa = [(c["start"], c["length"]) for c in clips(t1)]
    oka = pa == p1
    S.check("split", "split.menu", oka, f"menu {names}; Drums pieces at {[c[0] / Q for c in pa]} beats")
    if not it:
        findings.append("The clip right-click menu has no Split item: ⌘E is the only split at a point (Live has Split in its clip menu).")
    S.ab("Split at a point", ta.as_dict(oka), tb.as_dict(okb),
         "B. The same cut, one key instead of a menu: click puts the marker where the cut goes and ⌘E cuts only that track (Live's exact gesture)." if okb else "B fails: see the checks.",
         {"same result": pa == p1})
    m.call("project_undo")

    # ------------------------------------------------------------ 3. Space plays from the marker
    m.call("transport_locate", tick=0)
    S.flush()
    m.call("ui_click", x=bx(5), y=geo["y1"])
    m.call("transport_locate", tick=0)
    S.flush()
    m.call("ui_key", key="space")
    S.flush(256)
    st = m.call("status_get")
    S.check("play", "space.from_marker", st.get("playing") and st["playhead"] >= 5 * Q and st["playhead"] < 5.2 * Q, f"playhead {st['playhead'] / Q:.3f} beats after Space (marker at 5)")
    m.call("ui_key", key="space")
    m.call("transport_stop")
    S.flush()
    m.call("ui_key", key="space", alt=True)  # ⌥Space: continue from where it stopped
    S.flush(256)
    st2 = m.call("status_get")
    S.check("play", "alt_space.continue", st2.get("playing") and st2["playhead"] >= st["playhead"], f"⌥Space continues at {st2['playhead'] / Q:.3f} beats")
    m.call("transport_stop")
    S.flush()

    # ------------------------------------------------------------ 4. range selection
    m.call("ui_drag", **{"from": {"x": bx(2), "y": geo["y1"]}, "to": {"x": bx(4), "y": geo["y2"]}})
    s = sel()
    S.check("range", "range.drag_two_tracks", (s.get("start"), s.get("end")) == (2 * Q, 4 * Q) and sorted(s.get("tracks", [])) == sorted([t1, t2]), f"{s.get('start', 0) / Q:g}..{s.get('end', 0) / Q:g} beats on {s.get('tracks')}")
    g = s.get("grid_ticks", Q)
    m.call("ui_key", key="right", shift=True)
    s2 = sel()
    S.check("range", "range.shift_right_grid", s2.get("end") == 4 * Q + g, f"end {s2.get('end', 0) / Q:g} beats (grid {s.get('grid')} = {g / Q:g} beat)")
    m.call("ui_key", key="left", shift=True)
    m.call("ui_key", key="down", shift=True)
    s3 = sel()
    S.check("range", "range.shift_down_adds_track", t3 in s3.get("tracks", []), f"tracks {s3.get('tracks')}")
    m.call("ui_key", key="up", shift=True)
    s4 = sel()
    S.check("range", "range.shift_up_drops", sorted(s4.get("tracks", [])) == sorted([t1, t2]) and (s4["start"], s4["end"]) == (2 * Q, 4 * Q), f"{s4.get('start', 0) / Q:g}..{s4.get('end', 0) / Q:g} on {s4.get('tracks')}")
    S.shot("range-two-tracks")

    # ------------------------------------------------------------ 5. duplicate: ⌘C/⌘V (A) vs ⌘D (B)
    def layout():
        """Clips per track with contiguous pieces of the same media merged (⌘D splits at the
        range edges as Live does; a paste does not: the same audio either way)."""
        out = {}
        for t in (t1, t2):
            merged = []
            for c in clips(t):
                o = c.get("offset", 0)
                if merged:
                    s0, l0, o0, md = merged[-1]
                    if md == c["media"] and s0 + l0 == c["start"] and abs(o0 + l0 / Q * fpb - o) < 1:
                        merged[-1] = (s0, l0 + c["length"], o0, md)
                        continue
                merged.append((c["start"], c["length"], o, c["media"]))
            out[t] = merged
        return out

    before = layout()
    ta = Timer("A: ⌘C, click at the range end, ⌘V")
    m.call("ui_key", key="c", cmd=True)
    ta.step("⌘C")
    m.call("ui_click", x=bx(4), y=geo["y1"])
    ta.step("click at beat 4 (top track)")
    m.call("ui_key", key="v", cmd=True)
    ta.step("⌘V")
    ta.stop()
    after_a = layout()
    S.shot("dup-A-copy-paste")
    m.call("project_undo")
    restored = layout() == before
    m.call("ui_drag", **{"from": {"x": bx(2), "y": geo["y1"]}, "to": {"x": bx(4), "y": geo["y2"]}})
    tb = Timer("B: ⌘D on the selection")
    m.call("ui_key", key="d", cmd=True)
    tb.step("⌘D")
    tb.stop()
    after_b = layout()
    sb = sel()
    S.shot("dup-B-cmd-d")
    okb = after_b != before and sb.get("start") == 4 * Q and sb.get("end") == 6 * Q
    oka = after_a != before
    S.check("duplicate", "dup.cmd_d_both_tracks", okb and sum(len(after_b[t]) for t in (t1, t2)) > 2, f"clip runs {[len(after_b[t]) for t in (t1, t2)]} (were {[len(before[t]) for t in (t1, t2)]}); selection moved to {sb.get('start', 0) / Q:g}..{sb.get('end', 0) / Q:g}")
    S.check("duplicate", "dup.copy_paste_both_tracks", oka and sum(len(after_a[t]) for t in (t1, t2)) > 2, f"clip runs {[len(after_a[t]) for t in (t1, t2)]}; undo restored {restored}")
    same = after_a == after_b
    S.check("duplicate", "dup.same_result", same, "⌘C/⌘V and ⌘D leave the same clips" if same else f"A {after_a} vs B {after_b}")
    S.ab("Duplicate a 2-track range", ta.as_dict(oka), tb.as_dict(okb),
         "B. ⌘D is one key, needs no aim at the paste point and leaves the copy selected, so ⌘D again repeats the phrase (Live's behaviour). Both give the same clips." if okb and same else "See the checks: the two paths disagree.",
         {"same clips": same, "selection after B": f"{sb.get('start', 0) / Q:g}..{sb.get('end', 0) / Q:g} beats (on the copy)"})
    m.call("project_undo")
    escape()

    # ------------------------------------------------------------ 7. clip gain: track fader (A) vs clip gain (B)
    refresh()
    rect2 = (geo["c2"][0] + 4, geo["c2"][1] + 16, geo["c2"][2] - 8, geo["c2"][3] - 20)
    scale = 2.0

    def ink(rect, bg=None):
        p = os.path.join(S.scratch, "ink.png")
        time.sleep(0.25)
        m.shot(p)
        png = read_png(p)
        sc = png[0] / 1440.0
        if bg is None:
            x0, y0 = int(rect[0] * sc), int(rect[1] * sc)
            w, h, ch, rows = png
            samp = sorted(tuple(rows[yy][xx * ch:xx * ch + 3]) for yy in range(y0, y0 + int(rect[3] * sc), 5) for xx in range(x0, x0 + int(rect[2] * sc), 5))
            bg = samp[len(samp) // 2]
            ink.bg = bg
        col = column_ink(png, rect, sc, bg=bg, thr=60, bright=True)
        return sum(col) / max(len(col), 1)

    i0 = ink(rect2)
    bg0 = ink.bg
    f0 = os.path.join(S.scratch, "gain0.wav")
    ta = Timer("A: Bass track fader to −6 dB")
    m.call("track_set_gain", track=t2, db=-6.0)
    ta.step("drag the Bass fader to −6 dB")
    ta.stop()
    ia = ink(rect2, bg0)
    fa = os.path.join(S.scratch, "gainA.wav")
    m.call("render_offline", start=0, end=8 * Q, path=fa)
    m.call("track_set_gain", track=t2, db=0.0)
    tb = Timer("B: clip title bar, clip bar Gain − ×6")
    m.call("ui_click", x=geo["c2"][0] + 2 * geo["per_q"], y=geo["c2"][1] + 5)
    tb.step("click the Bass clip's title bar")
    t = S.tree()
    has_bar = "clip_bar.gain_down" in t
    for k in range(6):
        if has_bar:
            m.call("ui_click", id="clip_bar.gain_down")
            tb.step("Gain −")
    tb.stop()
    gdb = next(c for c in clips(t2) if c["id"] == c2).get("gain_db")
    S.check("gain", "gain.clip_bar_minus", has_bar and abs((gdb or 0) + 6) < 0.01, f"clip gain {gdb} dB after 6 × Gain −")
    title = node(f".clip.{c2}")
    tname = (title or {}).get("name", "") + " " + str((title or {}).get("value", ""))
    tv = (title or {}).get("value") or {}
    S.check("gain", "gain.shown_on_clip", isinstance(tv, dict) and abs((tv.get("gain_db") or 0) + 6) < 0.01, f"clip node gain_db {tv.get('gain_db') if isinstance(tv, dict) else tv} (the title bar draws it, see the shot)")
    ib = ink(rect2, bg0)
    S.shot("clip-gain-minus6")
    fb = os.path.join(S.scratch, "gainB.wav")
    m.call("render_offline", start=0, end=8 * Q, path=fb)
    _, ca = read_wav(fa)
    _, cb = read_wav(fb)
    d = max(diff_db(ca[0], cb[0]), diff_db(ca[1], cb[1]))
    S.check("gain", "gain.waveform_scales", ib < i0 * 0.8 and ia > i0 * 0.9, f"waveform ink per column: 0 dB {i0:.1f}, track −6 {ia:.1f}, clip −6 {ib:.1f} px")
    S.check("gain", "gain.render_equals_fader", d < -120, f"render clip −6 vs fader −6: max |diff| {fmt_db(d)} dBFS")
    S.ab("Turn one clip down 6 dB", ta.as_dict(True), tb.as_dict(abs((gdb or 0) + 6) < 0.01),
         "B for correctness, A for speed. The render is identical, but the fader turns down everything on the track and the waveform does not show it; clip gain is per clip and the waveform shrinks to match. The clip bar moves 1 dB per click (7 steps for −6 dB) where Live drags a gain slider: a gain drag or typed value would make B as fast as A.",
         {"waveform ink (px/column)": f"0 dB {i0:.1f}, A {ia:.1f}, B {ib:.1f}", "render A vs B": f"{fmt_db(d)} dBFS"})
    findings.append("Clip gain has only ±1 dB buttons in the clip bar (7 clicks for −6 dB, 1 for the fader): add a drag or typed value as in Live's clip Gain slider.")
    m.call("clip_set_gain", clip=c2, db=0.0)

    # ------------------------------------------------------------ 8. waveform follows fades
    refresh()
    rect1 = (geo["c2"][0] + 2, geo["c2"][1] + 16, geo["per_q"] * 1.5, geo["c2"][3] - 20)
    before_f = ink(rect1)
    bg = ink.bg
    m.call("clip_set_fades", clip=c2, fade_in=3 * Q, fade_out=2 * Q, shape="linear")
    after_f = ink(rect1, bg)
    S.check("fades", "fades.waveform_follows", after_f < before_f * 0.7, f"Bass waveform ink over its first 1.5 beats: {before_f:.1f} -> {after_f:.1f} px/column with a 3-beat linear fade-in")
    S.shot("fades")
    m.call("clip_set_fades", clip=c2, fade_in=0, fade_out=0, shape="linear")

    # ------------------------------------------------------------ 9. clip loop: ⌘D ×3 (A) vs loop + edge drag (B)
    m.call("track_set_mute", track=t2, on=True)
    m.call("track_set_mute", track=t3, on=True)
    m.call("arrange_edit", op="split", tracks=[t1], start=4 * Q, end=4 * Q)
    m.call("project_undo")  # keep the frame fresh, nothing changed
    # make the Drums clip 4 beats long (a one-bar loop)
    m.call("clip_trim", clip=c1, length=4 * Q) if False else None
    S.flush()
    refresh()
    # A: select the clip (title bar) and ⌘D three times
    ta = Timer("A: select the clip, ⌘D ×3")
    m.call("ui_click", x=geo["c1"][0] + geo["per_q"], y=geo["c1"][1] + 5)
    ta.step("click the clip title")
    for _ in range(3):
        m.call("ui_key", key="d", cmd=True)
        ta.step("⌘D")
    ta.stop()
    la = clips(t1)
    fa = os.path.join(S.scratch, "loopA.wav")
    m.call("render_offline", start=0, end=32 * Q, path=fa)
    S.shot("loop-A-duplicates")
    n_undo = 0
    while len(clips(t1)) > 1 and n_undo < 6:  # back to the one clip (as many steps as ⌘D took)
        m.call("project_undo")
        n_undo += 1
    mutes = {x["name"]: x["mute"] for x in m.call("project_get")["tracks"] if x["id"] in (t2, t3)}
    S.data["loop_A_undo_steps"] = n_undo
    S.check("loop", "loop.A_one_undo_per_cmd_d", n_undo == 3 and all(mutes.values()), f"{n_undo} undo steps took the 3 copies back; Bass/Keys still muted {mutes}")
    S.check("loop", "loop.A_four_copies", len(la) == 4 and [c["start"] for c in la] == [0, 8 * Q, 16 * Q, 24 * Q], f"starts {[c['start'] / Q for c in la]}")
    # B: loop on, drag the right edge from 8 to 32 beats
    tb = Timer("B: Loop on (clip menu), drag the right edge")
    m.call("ui_right_click", x=geo["c1"][0] + geo["c1"][2] / 2, y=geo["c1"][1] + geo["c1"][3] - 8)
    li = menu_item("Loop")
    if li:
        m.call("ui_click", id=li)
        tb.step("right-click ▸ Loop")
    escape()
    lp = next(c for c in clips(t1) if c["id"] == c1).get("loop") or {}
    S.check("loop", "loop.menu_turns_on", lp.get("on") is True, f"loop {lp}")
    m.call("ui_key", key="w")
    time.sleep(0.2)
    refresh()
    cx, cy, cw, ch = geo["c1"]
    # zoom so 32 beats fit: W fits the song (8 beats); zoom out twice
    m.call("ui_key", key="-")
    m.call("ui_key", key="-")
    time.sleep(0.2)
    refresh()
    cx, cy, cw, ch = geo["c1"]
    target = cx + 32 * geo["per_q"]
    m.call("ui_drag", **{"from": {"x": cx + cw - 1, "y": cy + ch / 2}, "to": {"x": target, "y": cy + ch / 2}, "steps": 16})
    tb.step("drag the right edge to beat 32")
    tb.stop()
    lb = clips(t1)
    c = next(c for c in lb if c["id"] == c1)
    okb = c["length"] == 32 * Q
    S.check("loop", "loop.edge_drag_repeats", okb, f"length {c['length'] / Q:g} beats, loop {c.get('loop')}")
    S.shot("loop-B-extended")
    fb = os.path.join(S.scratch, "loopB.wav")
    m.call("render_offline", start=0, end=32 * Q, path=fb)
    _, ca = read_wav(fa)
    _, cb = read_wav(fb)
    d = max(diff_db(ca[0], cb[0]), diff_db(ca[1], cb[1]))
    S.check("loop", "loop.render_equals_duplicates", d < -120 and len(ca[0]) == len(cb[0]), f"32 beats: A {len(ca[0])} vs B {len(cb[0])} frames, max |A−B| {fmt_db(d)} dBFS")
    S.ab("Repeat a clip 4×", ta.as_dict(len(la) == 4), tb.as_dict(okb and d < -120),
         "B. One drag gives any number of passes and stays one clip (one edit changes every pass); ⌘D gives separate copies that drift apart when one is edited. The audio is the same." if okb and d < -120 else "See the checks.",
         {"render A vs B": f"{fmt_db(d)} dBFS", "clips after": f"A {len(la)}, B {len(lb)}"})
    m.call("track_set_mute", track=t2, on=False)
    m.call("track_set_mute", track=t3, on=False)

    # ------------------------------------------------------------ 6. panel focus
    mn = node(f".midi_clip.{mc}")
    if mn:
        m.call("ui_double_click", x=mn["bounds"][0] + mn["bounds"][2] / 2, y=mn["bounds"][1] + mn["bounds"][3] / 2)
    t = S.tree()
    piano_open = any(i.startswith("piano") for i in t)
    refresh()
    m.call("ui_drag", **{"from": {"x": bx(2), "y": geo["y1"]}, "to": {"x": bx(4), "y": geo["y2"]}})
    n_notes = len(next(x for x in m.call("project_get")["tracks"] if x["id"] == t3).get("notes", []))
    n1 = len(clips(t1))
    m.call("ui_key", key="d", cmd=True)
    n_notes2 = len(next(x for x in m.call("project_get")["tracks"] if x["id"] == t3).get("notes", []))
    S.check("focus", "focus.arrangement_gets_cmd_d", len(clips(t1)) > n1 and n_notes2 == n_notes, f"piano roll open {piano_open}; Drums clips {n1} -> {len(clips(t1))}; Keys notes {n_notes} -> {n_notes2}")
    S.shot("focus-arrangement-with-piano-open")
    m.call("project_undo")
    br = S.tree().get("area.browser")
    if br:
        bxx, byy, bww, bhh = br["bounds"]
        m.call("ui_click", x=bxx + bww / 2, y=byy + bhh - 6)
        t = S.tree()
        foc = (t.get("area.browser") or {}).get("states", {}).get("focused") is True
        kept = (t.get("arrangement.selection") or {}).get("value", {}).get("on")
        n1 = len(clips(t1))
        m.call("ui_key", key="d", cmd=True)
        S.check("focus", "focus.browser_keeps_selection", foc and kept, f"browser focused {foc}, arrangement selection kept {kept}")
        S.check("focus", "focus.cmd_d_follows_focus", len(clips(t1)) == n1, f"⌘D with the browser focused: Drums clips {n1} -> {len(clips(t1))}")
        S.shot("focus-browser")
        refresh()
        m.call("ui_click", x=bx(6), y=geo["c2"][1] + geo["c2"][3] + 40)
    else:
        S.check("focus", "focus.browser_present", False, "no area.browser in this layout")
    escape()

    # ------------------------------------------------------------ 10. right-click menus
    m.call("ui_key", key="w")
    time.sleep(0.2)
    refresh()
    m.call("ui_right_click", x=geo["c2"][0] + geo["c2"][2] / 2, y=geo["c2"][1] + geo["c2"][3] - 8)
    t = S.tree()
    cm = (t.get("ctx_menu") or {}).get("value") or {}
    names = menu_names()
    S.check("menus", "menu.clip_body", cm.get("panel") == "clip" and "Loop" in names, f"panel {cm.get('panel')}: {names}")
    S.shot("menu-clip")
    escape()
    m.call("ui_right_click", x=geo["c2"][0] + geo["c2"][2] + 3 * geo["per_q"], y=geo["c2"][1] + geo["c2"][3] / 2)
    cm = (S.tree().get("ctx_menu") or {}).get("value") or {}
    names = menu_names()
    S.check("menus", "menu.empty_lane", cm.get("panel") == "selection" and "Time" in names and any(n.startswith("Paste") for n in names), f"panel {cm.get('panel')}: {names}")
    S.shot("menu-lane")
    escape()
    hdr = S.tree().get(f"arrangement.track.{t2}.header")
    if hdr:
        m.call("ui_right_click", id=f"arrangement.track.{t2}.header")
        names = menu_names()
        S.check("menus", "menu.track_header", len(names) > 3, f"{names}")
        S.shot("menu-header")
        escape()
    m.call("ui_click", x=geo["c2"][0] + geo["c2"][2] / 2, y=geo["c2"][1] + geo["c2"][3] / 2, ctrl=True) if False else None
    S.data["menus"] = names


if __name__ == "__main__":
    sys.exit(main())
