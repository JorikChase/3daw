#!/usr/bin/env python3
"""D118 arrangement edits: user test and A/B over MCP -> docs/tests/arr-edits/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, dialogs on the stub) in the
Arrange + Session layout and does what Jorik would do in Live (Live 12 manual sections cited in
docs/tests/arr-edits/report.md):

  1. a time selection over two tracks, → moves the sound inside it by the grid (cut at the
     range edges), ↑/↓ move it to the next track, ⌘→ off the grid;
  2. R reverses the audio inside a time selection; a selection holding MIDI is left alone;
  3. ⌘D duplicates a time selection right after itself and the selection follows;
  4. Shift-drag at a clip edge stretches it (warped), alone or with the other selected clips.

Each one is rendered (render_offline) and the renders prove the sound moved / reversed / doubled
in time. A/B: the old way to the same result (cut + paste, split + select + R, copy + paste, or
for stretch the plain edge drag that only trims) vs the D118 keys, renders compared.

    python3 -I scripts/usertest_arr_edits.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db  # noqa: E402

SR = 48000
BPM = 120
FPB = SR * 60 // BPM  # frames per beat (24000)


def bursts(beats, f0, df, amp=0.8):
    """One decaying sine burst per beat, each at its own pitch (beat k: f0 + k·df Hz)."""
    out = []
    for i in range(beats * FPB):
        k, b = divmod(i, FPB)
        t = b / SR
        out.append(amp * math.sin(2 * math.pi * (f0 + k * df) * t) * math.exp(-t * 14))
    return out


def mono(chans):
    return [0.5 * (a + b) for a, b in zip(chans[0], chans[1])] if len(chans) > 1 else list(chans[0])


def onsets(x, thr=0.05):
    """Beat positions (in beats) where the 5 ms envelope crosses `thr` upwards."""
    w = SR // 200
    out, on = [], False
    for k in range(0, len(x) - w, w):
        e = max(abs(v) for v in x[k:k + w])
        if not on and e > thr:
            out.append(round(k / FPB, 2))
            on = True
        elif on and e < thr * 0.3:
            on = False
    return out


def corr(a, b):
    n = min(len(a), len(b))
    if n == 0:
        return 0.0
    sab = sum(a[i] * b[i] for i in range(n))
    saa = sum(a[i] * a[i] for i in range(n))
    sbb = sum(b[i] * b[i] for i in range(n))
    return sab / math.sqrt(saa * sbb) if saa > 0 and sbb > 0 else 0.0


def save16(path, x):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, v)) * 32000)) for v in x))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/arr-edits")
    a = ap.parse_args()
    findings = [
        "Manual gaps (decided by D118's wording, flagged for Jorik): the Live 12 manual says ←/→ nudge a selection (§6.9, §42.16, §42.26.1) but not by how much or whether clips are cut at the range edges; 3DAW moves by the grid and cuts at the edges. ↑/↓ moving material between tracks is D118's request: the manual only moves the insert marker between tracks with them (§6.9). Here they move to the next track of the same kind (audio / MIDI), keeping a multi-track block's shape.",
        "§42.16 names the stretch gesture \"Shift drag in clip title bar\" and limits it to warped clips; D118 asks for the edge. 3DAW stretches on a Shift-press at the edge handles or within 10 pt of an edge (title bar or body), and switches Warp on for an unwarped clip (keeping its sound) instead of refusing.",
        "⌘D placement (right after the selection, overwriting, selection on the copy) is not spelled out in the manual; it is unchanged from the live-workflow pass and matches what Live does on screen.",
        "R on a time selection is two undo steps (the cut at the range edges, then the swap to the reversed sample, which renders off the UI thread). Live 12 manual §8.4.2: the reversed sample replaces the clip's sample, as here (`<name>-R.wav`).",
        "Automation inside a moved time range follows its material when the tracks stay (Live's envelopes move with clips unless Lock Envelopes is on); moving to another track leaves the automation where it is, since the parameters differ.",
    ]
    with Session("arr-edits", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report(
        "D118 arrangement edits",
        "Song: Drums and Bass, 8 beats of audio each at 120 BPM (one sine burst per beat, each beat at its own pitch, so every move, reversal and stretch is measurable in the render), and Keys (a MIDI clip). The Arrange + Session layout, zoomed with W and H. Every input goes through the OS event queue (ui_click / ui_drag / ui_key), the same path as the mouse and keyboard. Live behaviour from the Live 12 manual only (clean-room): §6.9 Selecting Clips and Time (nudge a selection with ←/→, reverse a time selection, MIDI excluded, ⌥ arrows to clip edges), §6.10 Using the Editing Grid (Cmd bypasses the grid), §42.16 Arrangement View shortcuts (Nudge Selection ←/→, Reverse Audio Clip Selection R, Stretch Warped Clip ⇧-drag), §42.26.1 Move Clips with Arrow Keys, §8.4.2 Reversing Samples (a new reversed sample replaces the clip's), §10.5.9.8 MIDI Reverse (note editor).",
        findings)


def run(S, findings):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    assert abs(pj.get("tempo_bpm", 120) - BPM) < 1e-6, "the test expects 120 BPM"
    src = {"drums": bursts(8, 300, 80), "bass": bursts(8, 1100, 60, 0.5)}
    media = {}
    for k, x in src.items():
        p = os.path.join(S.scratch, k + ".wav")
        write_wav(p, x, SR)
        media[k] = m.call("media_import", path=p)["media"]
    t1 = m.call("track_add", name="Drums", color=0xF2A33A)["created"]
    t2 = m.call("track_add", name="Bass", color=0x4CC2D6)["created"]
    c1 = m.call("clip_add", track=t1, media=media["drums"], start=0, length=8 * Q, name="drums")["created"]
    c2 = m.call("clip_add", track=t2, media=media["bass"], start=0, length=8 * Q, name="bass")["created"]
    t3 = m.call("track_add", name="Keys", kind="midi", color=0x9B7BFF)["created"]
    mc = m.call("midi_clip_add", track=t3, start=0, length=8 * Q)["created"]
    for k, key in enumerate((60, 64, 67, 72)):
        m.call("note_add", clip=mc, tick=k * Q, length=Q // 2, key=key)
    audio = os.path.join(S.out, "audio")
    os.makedirs(audio, exist_ok=True)

    def clips(t):
        tr = next(x for x in m.call("project_get")["tracks"] if x["id"] == t)
        return sorted(tr.get("clips", []), key=lambda c: c["start"])

    def node(suffix, tree=None):
        tree = tree or S.tree()
        return next((n for i, n in tree.items() if i.endswith(suffix)), None)

    def sel():
        return (S.tree().get("arrangement.selection") or {}).get("value") or {}

    def render(name, beats=16, keep=True):
        f = os.path.join(S.scratch, name + ".wav")
        m.call("render_offline", start=0, end=beats * Q, path=f)
        _, ch = read_wav(f)
        x = mono(ch)
        if keep:
            save16(os.path.join(audio, name + ".wav"), x)
        time.sleep(0.2)
        refresh()  # the view may have scrolled while rendering
        return x

    def undo(n):
        for _ in range(n):
            m.call("project_undo")
        time.sleep(0.2)

    def pristine():
        a_, b_ = clips(t1), clips(t2)
        ok_ = lambda cs, md: len(cs) == 1 and cs[0]["start"] == 0 and cs[0]["length"] == 8 * Q and cs[0]["media"] == md and not cs[0].get("warp", {}).get("on")
        return ok_(a_, media["drums"]) and ok_(b_, media["bass"])

    def reset(label):
        """Undo until the song is as it was set up (each section starts from the same song)."""
        n = 0
        while not pristine() and n < 30:
            m.call("project_undo")
            n += 1
        time.sleep(0.2)
        m.call("ui_click", x=bx(5), y=geo["y2"] + 200)  # clear the selection
        S.data.setdefault("undos", {})[label] = n
        refresh()
        S.data.setdefault("geo", {})[label] = dict(geo)

    def seg(x, b0, b1):
        return x[int(b0 * FPB):int(b1 * FPB)]

    time.sleep(0.3)
    x, y, w, h = node(f".clip.{c1}")["bounds"]
    m.call("ui_click", x=x + w / 2, y=y + h * 3 + 200)  # empty space under the tracks: focus the arrangement
    m.call("ui_key", key="w")
    m.call("ui_key", key="h")
    time.sleep(0.2)
    geo = {}

    def visible(track, t):
        """Bounds and start of the first clip of `track` drawn on screen."""
        for c in clips(track):
            n = node(f".clip.{c['id']}", t)
            if n:
                return n["bounds"], c["start"], c["length"]
        return None

    def refresh():
        t = S.tree()
        v1, v2 = visible(t1, t), visible(t2, t)
        if v1 is None or v2 is None:  # scrolled away: W shows the whole song again
            m.call("ui_key", key="w")
            time.sleep(0.2)
            geo.pop("per_q", None)
            t = S.tree()
            v1, v2 = visible(t1, t), visible(t2, t)
        geo["c1"], s1, l1 = v1
        geo["c2"] = v2[0]
        if "per_q" not in geo:
            geo["per_q"] = geo["c1"][2] / (l1 / Q)  # the zoom stays unless W was pressed
        geo["x0"] = geo["c1"][0] - (s1 / Q) * geo["per_q"]
        geo["y1"] = geo["c1"][1] + geo["c1"][3] * 0.7
        geo["y2"] = geo["c2"][1] + geo["c2"][3] * 0.7
        geo["t1"] = geo["c1"][1] + 5
    refresh()

    def click(beat, y):
        refresh()
        m.call("ui_click", x=bx(beat), y=y)

    def bx(beat):
        return geo["x0"] + beat * geo["per_q"] + 0.5

    def drag_sel(b0, b1, y0, y1):
        """Drag a time selection b0..b1 (snapped to the beat; starting a little inside so a
        clip's edge handle is not hit)."""
        refresh()
        m.call("ui_drag", **{"from": {"x": bx(b0 + 0.2), "y": y0}, "to": {"x": bx(b1 - 0.2), "y": y1}})
        time.sleep(0.1)

    S.shot("song")
    m.call("track_set_mute", track=t3, on=True)  # the MIDI track has no instrument sound here anyway
    base = render("00-before")
    S.check("setup", "render.onsets", onsets(base)[:8] == [float(k) for k in range(8)], f"onsets (beats) {onsets(base)[:10]}")

    # ------------------------------------------------------------ 1. arrows move the material
    drag_sel(2, 4, geo["y1"], geo["y2"])
    s = sel()
    g = s.get("grid_ticks") or Q
    S.check("move", "range.two_tracks", (s.get("start"), s.get("end")) == (2 * Q, 4 * Q) and sorted(s.get("tracks", [])) == sorted([t1, t2]), f"{s.get('start', 0) / Q:g}..{s.get('end', 0) / Q:g} beats on {s.get('tracks')}, grid {s.get('grid')}")
    presses = max(1, (2 * Q) // g)
    tb = Timer("B: select 2..4 on Drums+Bass, → by the grid (D118)")
    tb.step("drag 2..4 over Drums and Bass")
    for _ in range(presses):
        m.call("ui_key", key="right")
        tb.step("→")
    tb.stop()
    time.sleep(0.2)
    d = presses * g
    s2 = sel()
    cl = [(c["start"] / Q, c["length"] / Q) for c in clips(t1)]
    moved = any(abs(st - (2 + d / Q)) < 1e-9 and abs(ln - 2) < 1e-9 for st, ln in cl)
    S.check("move", "move.right_material", moved and all(not (st < 4 and st + ln > 2) or st >= 2 + d / Q for st, ln in cl), f"Drums pieces (start, length in beats): {cl}")
    S.check("move", "move.selection_follows", s2.get("start") == 2 * Q + d, f"selection now {s2.get('start', 0) / Q:g}..{s2.get('end', 0) / Q:g} beats after {presses} × → (grid {g / Q:g} beat)")
    S.shot("move-right")
    xb = render("01-move-right-B")
    ob = onsets(xb)
    exp = sorted(set([0.0, 1.0] + [2 + d / Q, 3 + d / Q] + [float(k) for k in range(int(4 + d / Q), 8)]))
    S.check("move", "move.render_sound_moved", ob[:len(exp)] == exp and max(abs(v) for v in seg(xb, 2, 2 + d / Q)) < 0.02, f"render onsets {ob} (expected {exp}); beats 2..{2 + d / Q:g} silent")
    S.check("move", "move.render_same_burst", corr(seg(xb, 2 + d / Q, 4 + d / Q), seg(base, 2, 4)) > 0.999, f"moved audio vs original beats 2..4: correlation {corr(seg(xb, 2 + d / Q, 4 + d / Q), seg(base, 2, 4)):.5f}")
    undo(presses)
    xu = render("tmp-undo", keep=False)
    S.check("move", "move.undo_each_press", diff_db(xu, base) < -100 and len(clips(t1)) == 1, f"{presses} × ⌘Z (one per press): render vs before {fmt_db(diff_db(xu, base))} dBFS, Drums clips {len(clips(t1))}")
    # A: the old way (before D118 → only moved the highlight): cut, click the destination, paste
    ta = Timer("A: ⌘X the range, click at the destination, ⌘V (old way)")
    drag_sel(2, 4, geo["y1"], geo["y2"])
    ta.step("drag 2..4 over Drums and Bass")
    m.call("ui_key", key="x", cmd=True)
    ta.step("⌘X")
    click(2 + d / Q + 0.2, geo["y1"])  # snaps to the beat
    ta.step(f"click Drums at beat {2 + d / Q:g}")
    m.call("ui_key", key="v", cmd=True)
    ta.step("⌘V")
    ta.stop()
    time.sleep(0.2)
    xa = render("01-move-right-A-cut-paste")
    dab = diff_db(xa, xb)
    S.ab("Move the sound of beats 2..4 on two tracks later by the grid", ta.as_dict(dab < -100), tb.as_dict(moved),
         "B. Same audio (the renders match), fewer steps, and the selection stays on the material for the next press. Before D118 → only moved the highlight (the A path was the only way).",
         {"render A vs B": f"{fmt_db(dab)} dBFS", "distance": f"{d / Q:g} beat(s) = {presses} press(es)"})
    S.check("move", "move.ab_same_audio", dab < -100, f"cut+paste vs arrows: max |A−B| {fmt_db(dab)} dBFS")
    S.data["move_A_clips"] = {"drums": [(c["start"] / Q, c["length"] / Q, c["offset"]) for c in clips(t1)], "bass": [(c["start"] / Q, c["length"] / Q, c["offset"]) for c in clips(t2)]}
    S.data["move_B_onsets"] = ob
    S.data["move_A_onsets"] = onsets(xa)
    reset("after move A")
    # ↓: Drums 0..2 to Bass, replacing Bass 0..2
    drag_sel(0, 2, geo["y1"], geo["y1"])
    m.call("ui_key", key="down")
    time.sleep(0.2)
    s3 = sel()
    bass = [(c["start"] / Q, c["length"] / Q, c["media"]) for c in clips(t2)]
    S.check("move", "move.down_to_bass", any(st == 0 and ln == 2 and md == media["drums"] for st, ln, md in bass) and s3.get("tracks") == [t2], f"Bass clips (start, length, media): {bass}; selection on {s3.get('tracks')}")
    S.shot("move-down")
    xd = render("02-move-down", beats=8)
    S.check("move", "move.down_render", corr(seg(xd, 0, 2), seg(base, 0, 2)) < 0.99 and max(abs(v) for v in seg(xd, 0, 2)) > 0.1, f"beats 0..2 now drums only (corr vs before {corr(seg(xd, 0, 2), seg(base, 0, 2)):.3f})")
    reset("after move down")
    # ⌘→: off the grid (one screen point)
    click(2, geo["t1"])  # title bar: the clip
    m.call("ui_key", key="right", cmd=True)
    time.sleep(0.2)
    st = clips(t1)[0]["start"]
    S.data["fine_sel"] = sel()
    S.check("move", "move.cmd_fine", 0 < st < g, f"⌘→ moved the clip {st / Q:.4f} beats (< grid {g / Q:g})")
    reset("after fine")

    # ------------------------------------------------------------ 2. R on a time selection
    m.call("track_set_mute", track=t2, on=True)
    solo = render("tmp-drums", beats=8, keep=False)
    tb = Timer("B: select 1..3 on Drums, R (D118)")
    drag_sel(1, 3, geo["y1"], geo["y1"])
    tb.step("drag 1..3 on Drums")
    m.call("ui_key", key="r")
    tb.step("R")
    tb.stop()
    ok = False
    for _ in range(40):
        time.sleep(0.25)
        if any(c["media"] != media["drums"] for c in clips(t1)):
            ok = True
            break
    cl = [(c["start"] / Q, c["length"] / Q, c["media"] != media["drums"]) for c in clips(t1)]
    S.check("reverse", "reverse.range_split_and_reversed", ok and (1.0, 2.0, True) in cl and sum(r for _, _, r in cl) == 1, f"Drums pieces (start, length, reversed): {cl}")
    S.shot("reverse-range")
    xr = render("03-reverse-B", beats=8)
    want = list(reversed(seg(solo, 1, 3)))
    cr = corr(seg(xr, 1, 3), want)
    S.check("reverse", "reverse.render_backwards", cr > 0.99 and corr(seg(xr, 0, 1), seg(solo, 0, 1)) > 0.999 and corr(seg(xr, 3, 8), seg(solo, 3, 8)) > 0.999, f"beats 1..3 vs the original played backwards: correlation {cr:.4f}; outside the range unchanged")
    reset("after reverse B")  # the split and the swap
    ta = Timer("A: select 1..3, ⌘E, click the middle piece, R (old way)")
    drag_sel(1, 3, geo["y1"], geo["y1"])
    ta.step("drag 1..3 on Drums")
    m.call("ui_key", key="e", cmd=True)
    ta.step("⌘E")
    click(2, geo["t1"])
    ta.step("click the middle piece's title bar")
    m.call("ui_key", key="r")
    ta.step("R")
    ta.stop()
    for _ in range(40):
        time.sleep(0.25)
        if any(c["media"] != media["drums"] for c in clips(t1)):
            break
    xa = render("03-reverse-A-split-click-R", beats=8)
    dab = diff_db(xa, xr)
    S.ab("Reverse beats 1..3 of the Drums", ta.as_dict(dab < -100), tb.as_dict(ok),
         "B. The same render in two steps instead of four; before D118 R needed a clip selection, so the range had to be split and the piece clicked first.",
         {"render A vs B": f"{fmt_db(dab)} dBFS", "B vs backwards original": f"correlation {cr:.4f}"})
    S.check("reverse", "reverse.ab_same_audio", dab < -100, f"split+click+R vs R on the range: {fmt_db(dab)} dBFS")
    reset("after reverse A")
    m.call("track_set_mute", track=t2, on=False)
    n0 = len(clips(t2)) + len(clips(t3))
    y3 = node(f".midi_clip.{mc}")
    drag_sel(1, 3, geo["y2"], (y3["bounds"][1] + y3["bounds"][3] * 0.7) if y3 else geo["y2"] + 60)
    m.call("ui_key", key="r")
    time.sleep(1.0)
    st = m.call("status_get")
    msg = str(st.get("message") or st.get("status") or st)
    S.check("reverse", "reverse.midi_refused", len(clips(t2)) + len(clips(t3)) == n0 and all(c["media"] == media["bass"] for c in clips(t2)), f"Bass+Keys range with a MIDI clip: nothing changed ({n0} clips); status: {msg[:160]}")
    S.shot("reverse-midi-refused")

    # ------------------------------------------------------------ 3. ⌘D duplicate
    tb = Timer("B: select 0..2 on both tracks, ⌘D (D118)")
    drag_sel(0, 2, geo["y1"], geo["y2"])
    tb.step("drag 0..2 over Drums and Bass")
    m.call("ui_key", key="d", cmd=True)
    tb.step("⌘D")
    tb.stop()
    time.sleep(0.2)
    s4 = sel()
    xdb = render("04-duplicate-B", beats=8)
    okd = s4.get("start") == 2 * Q and s4.get("end") == 4 * Q
    S.check("duplicate", "duplicate.selection_on_copy", okd, f"selection {s4.get('start', 0) / Q:g}..{s4.get('end', 0) / Q:g} beats")
    cd = corr(seg(xdb, 2, 4), seg(base, 0, 2))
    S.check("duplicate", "duplicate.render_copy", cd > 0.999 and corr(seg(xdb, 4, 8), seg(base, 4, 8)) > 0.999, f"beats 2..4 vs 0..2: correlation {cd:.5f}; 4..8 unchanged")
    S.shot("duplicate")
    reset("after duplicate B")
    ta = Timer("A: ⌘C, click at beat 2, ⌘V (old way)")
    drag_sel(0, 2, geo["y1"], geo["y2"])
    ta.step("drag 0..2 over Drums and Bass")
    m.call("ui_key", key="c", cmd=True)
    ta.step("⌘C")
    click(2.2, geo["y1"])  # snaps to beat 2
    ta.step("click Drums at beat 2")
    m.call("ui_key", key="v", cmd=True)
    ta.step("⌘V")
    ta.stop()
    time.sleep(0.2)
    xda = render("04-duplicate-A-copy-paste", beats=8, keep=False)
    dab = diff_db(xda, xdb)
    S.ab("Duplicate beats 0..2 of two tracks", ta.as_dict(dab < -100), tb.as_dict(okd),
         "B: one key, the same audio, and the selection lands on the copy so ⌘D again continues the row.",
         {"render A vs B": f"{fmt_db(dab)} dBFS"})
    S.check("duplicate", "duplicate.ab_same_audio", dab < -100, f"copy+paste vs ⌘D: {fmt_db(dab)} dBFS")
    reset("after duplicate A")

    # ------------------------------------------------------------ 4. Shift-drag stretch
    refresh()
    m.call("track_set_mute", track=t2, on=True)
    right = geo["c1"][0] + geo["c1"][2] - 2
    ta = Timer("A: drag the right edge 8 → 16 beats (no Shift: trims)")
    m.call("ui_drag", **{"from": {"x": right, "y": geo["y1"]}, "to": {"x": bx(16), "y": geo["y1"]}})
    ta.step("drag the Drums clip's right edge")
    ta.stop()
    time.sleep(0.2)
    ca = clips(t1)[0]
    xa = render("05-stretch-A-plain-edge", beats=16)
    S.check("stretch", "stretch.plain_edge_trims", not ca.get("warp", {}).get("on") and onsets(xa)[:8] == [float(k) for k in range(8)], f"plain edge drag: length {ca['length'] / Q:g} beats, warp {ca.get('warp', {}).get('on')}, onsets {onsets(xa)[:9]} (not stretched)")
    reset("after plain edge")
    tb = Timer("B: ⇧-drag the right edge 8 → 16 beats (D118)")
    m.call("ui_drag", **{"from": {"x": right, "y": geo["y1"]}, "to": {"x": bx(16), "y": geo["y1"]}, "modifiers": {"shift": True}, "hold": True})
    tb.step("⇧-drag the Drums clip's right edge")
    tr = m.call("ui_get_tree")
    cur = (tr.get("pointer") or {}).get("cursor")
    S.check("stretch", "stretch.cursor", cur == "stretch", f"cursor during the drag: {cur}")
    S.shot("stretch-drag")
    m.call("ui_click", x=bx(5), y=geo["y2"] + 200)  # a held gesture ends without a release: nothing applied
    S.check("stretch", "stretch.held_preview_not_applied", clips(t1)[0]["length"] == 8 * Q, "the held drag (screenshot) changed nothing until released")
    m.call("ui_drag", **{"from": {"x": right, "y": geo["y1"]}, "to": {"x": bx(16), "y": geo["y1"]}, "modifiers": {"shift": True}})
    tb.stop()
    time.sleep(0.3)
    cb = clips(t1)[0]
    S.check("stretch", "stretch.clip", cb["length"] == 16 * Q and cb.get("warp", {}).get("on"), f"length {cb['length'] / Q:g} beats, warp {cb.get('warp', {}).get('on')}")
    xs = render("05-stretch-B-shift-edge", beats=16)
    os_ = onsets(xs, thr=0.04)
    want = [float(2 * k) for k in range(8)]
    near = len(os_) >= 8 and all(abs(a - b) < 0.1 for a, b in zip(os_[:8], want))
    S.check("stretch", "stretch.render_half_speed", near, f"render onsets {os_[:9]} (expected every 2 beats: {want})")
    S.shot("stretch-done")
    S.ab("Make the 8-beat Drums clip last 16 beats", ta.as_dict(False), tb.as_dict(near),
         "B. A plain edge drag only trims or extends the clip window (the audio keeps its speed); ⇧-drag warps it, so the same material plays at half speed over 16 beats. Before D118 this needed Warp on in the clip view and a dragged end marker.",
         {"onsets A": str(onsets(xa)[:8]), "onsets B": str(os_[:8])})
    reset("after stretch")
    # two selected clips stretch together
    m.call("track_set_mute", track=t2, on=False)
    refresh()
    m.call("ui_click", x=bx(5), y=geo["y2"] + 200)  # clear the clip selection
    m.call("ui_drag", **{"from": {"x": bx(4), "y": geo["t1"]}, "to": {"x": bx(4), "y": geo["t1"]}, "modifiers": {"cmd": True}, "steps": 1})
    m.call("ui_drag", **{"from": {"x": bx(4), "y": geo["c2"][1] + 5}, "to": {"x": bx(4), "y": geo["c2"][1] + 5}, "modifiers": {"cmd": True}, "steps": 1})
    right2 = geo["c2"][0] + geo["c2"][2] - 2
    m.call("ui_drag", **{"from": {"x": right2, "y": geo["y2"]}, "to": {"x": bx(12), "y": geo["y2"]}, "modifiers": {"shift": True}})
    time.sleep(0.3)
    l1, l2 = clips(t1)[0]["length"], clips(t2)[0]["length"]
    S.check("stretch", "stretch.multi", l1 == l2 == 12 * Q, f"Drums {l1 / Q:g}, Bass {l2 / Q:g} beats after ⇧-dragging the Bass edge with both selected")
    S.shot("stretch-two")
    undo(1)


if __name__ == "__main__":
    sys.exit(main())
