#!/usr/bin/env python3
"""D151–D153 moving material in the arrangement: user test over MCP -> docs/tests/arr-moves/.

Launches its own 3DAW (scratch HOME and --prefs, `--offscreen --no-audio --no-plugin-scan`: the
window renders for screenshots but never comes to the front; dialogs on the stub) in the
Arrange + Session layout and does what Jorik does in Live:

  1. a time selection over Drums, Bass (audio) and Keys (MIDI), inside clips that stick out on
     both sides, with volume automation on Drums: → three times. The clips and the envelope are
     cut at the range edges, only the inside moves (by the grid), the outside stays, the
     selection follows, the MIDI notes inside play 3 beats later, the audio parts keep their
     sample offsets: the render of the moved part equals the original part, shifted, to the
     sample. One undo step per press; redo restores each exactly.
  2. ↓ moves a range of Drums onto Bass with its volume automation (D151): Bass plays the Drums
     audio there at the Drums volume, and its own volume everywhere else.
  3. D152 overlaps on Perc (clips 0..4 and 8..16): drag the first partly and fully over the
     second, move it away again (nothing comes back, ⌘Z does), the same with → and with an
     ⌥-drag copy (D144); a longer clip dropped over a shorter one removes it.
  4. D153: a partly empty range moved onto a clip replaces only where its material lands.
  5. Save, quit, reopen: the moved project and its undo history are the same; a crash after a
     move (SIGKILL once the backup is current) recovers the same project.

Every input goes through the OS event queue (ui_drag / ui_click / ui_key), the mouse's and
keyboard's path. Renders: render_offline of the song before and after, compared offline.

    python3 -I scripts/usertest_arr_moves.py [--bin zig-out/bin/3daw]
"""
import argparse, json, math, os, shutil, signal, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q, launch_args  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db  # noqa: E402

SR = 48000
BPM = 120
FPB = SR * 60 // BPM  # frames per beat (24000)
EXACT = -90.0  # dBFS: "the same samples" (16-bit sources, float renders)


def bursts(beats, f0, df, amp=0.5):
    """One decaying sine burst per beat, each at its own pitch (beat k: f0 + k·df Hz)."""
    out = []
    for i in range(beats * FPB):
        k, b = divmod(i, FPB)
        t = b / SR
        out.append(amp * math.sin(2 * math.pi * (f0 + k * df) * t) * math.exp(-t * 9))
    return out


def mono(chans):
    return [0.5 * (a + b) for a, b in zip(chans[0], chans[1])] if len(chans) > 1 else list(chans[0])


def seg(x, b0, b1):
    return x[int(round(b0 * FPB)):int(round(b1 * FPB))]


def peak(x):
    return max((abs(v) for v in x), default=0.0)


def corr(a, b):
    n = min(len(a), len(b))
    sab = sum(a[i] * b[i] for i in range(n))
    saa = sum(a[i] * a[i] for i in range(n))
    sbb = sum(b[i] * b[i] for i in range(n))
    return sab / math.sqrt(saa * sbb) if saa > 0 and sbb > 0 else 0.0


def env_at(points, t):
    """The engine's envelope value at tick t (linear segments; the tests use bend 0)."""
    pts = sorted(points, key=lambda p: p["tick"])
    if not pts:
        return None
    if t <= pts[0]["tick"]:
        return pts[0]["value"]
    last = None
    for i, p in enumerate(pts):
        if p["tick"] <= t:
            last = i
    if last == len(pts) - 1:
        return pts[-1]["value"]
    a, b = pts[last], pts[last + 1]
    if b["tick"] == a["tick"]:
        return b["value"]
    u = (t - a["tick"]) / (b["tick"] - a["tick"])
    return a["value"] + (b["value"] - a["value"]) * u


def diffs(a, b, path="", out=None):
    """Where two project_get values differ (paths), for a report line."""
    out = [] if out is None else out
    if type(a) != type(b):
        out.append(f"{path}: {str(a)[:60]} != {str(b)[:60]}")
    elif isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            diffs(a.get(k), b.get(k), f"{path}.{k}", out)
    elif isinstance(a, list):
        if len(a) != len(b):
            out.append(f"{path}: {len(a)} vs {len(b)} items")
        else:
            for i, (x, y) in enumerate(zip(a, b)):
                diffs(x, y, f"{path}[{i}]", out)
    elif a != b:
        out.append(f"{path}: {str(a)[:60]} != {str(b)[:60]}")
    return out


def strip(v):
    """project_get without runtime-only fields (the revision; a media file's size and hash are
    only filled in once the project is saved)."""
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k not in ("revision", "bytes", "hash")}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/arr-moves")
    a = ap.parse_args()
    prefs_root = tempfile.mkdtemp(prefix="3daw-ut-arr-moves-prefs-")
    prefs = os.path.join(prefs_root, "prefs")
    findings = []
    try:
        with Session("arr-moves", a.out, a.bin, args=("--offscreen", "--prefs", prefs)) as S:
            run(S, prefs, findings)
    finally:
        shutil.rmtree(prefs_root, ignore_errors=True)
    return S.write_report(
        "D151–D153 moving material (Live)",
        "Song at 120 BPM: Drums and Bass (16 beats of audio each, one sine burst per beat at its own pitch, so every sample is traceable to its source position), Keys (a MIDI clip 0..16 with one note per beat), Perc (two clips: 0..4 and 8..16), Drums with a volume ramp. The Arrange + Session layout zoomed to the song. Every input goes through the OS event queue (ui_drag / ui_click / ui_key). Behaviour per D118, D144, D151–D153; Live 12 manual only (clean-room). The full write-up with what could not be verified against Live is `report.md`'s Notes section.",
        findings,
        notes=NOTES)


NOTES = [
    "Stepping a range with the arrow keys moves its material one grid step per press, and each press is an edit of its own: the moved part covers the next grid step of whatever lies there, including the part of its own clip that stuck out of the range (D152). Three → presses on 5..7 therefore leave the right-hand rest of each clip from 10 beats on, not from 7. Live does the same as far as the manual describes (every nudge is an edit; there is no floating selection), but this was not compared with Live in this pass.",
]


def run(S, prefs, findings):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    assert abs(pj.get("tempo_bpm", 120) - BPM) < 1e-6, "the test expects 120 BPM"
    src = {"drums": bursts(16, 300, 40), "bass": bursts(16, 1500, 30, 0.35), "perc": bursts(8, 2600, 70, 0.4)}
    media = {}
    for k, x in src.items():
        p = os.path.join(S.scratch, k + ".wav")
        write_wav(p, x, SR)
        media[k] = m.call("media_import", path=p)["media"]
    tD = m.call("track_add", name="Drums", color=0xF2A33A)["created"]
    tB = m.call("track_add", name="Bass", color=0x4CC2D6)["created"]
    tK = m.call("track_add", name="Keys", kind="midi", color=0x9B7BFF)["created"]
    tP = m.call("track_add", name="Perc", color=0x9BD36B)["created"]
    cD = m.call("clip_add", track=tD, media=media["drums"], start=0, length=16 * Q, name="drums")["created"]
    m.call("clip_add", track=tB, media=media["bass"], start=0, length=16 * Q, name="bass")
    mc = m.call("midi_clip_add", track=tK, start=0, length=16 * Q)["created"]
    m.call("notes_add", clip=mc, notes=[{"tick": k * Q + Q // 4, "length": Q // 4, "key": 48 + k} for k in range(16)])
    p1 = m.call("clip_add", track=tP, media=media["perc"], start=0, length=4 * Q, name="p1")["created"]
    p2 = m.call("clip_add", track=tP, media=media["perc"], start=8 * Q, length=8 * Q, name="p2")["created"]
    lane = m.call("auto_lane_add", track=tD, addr={"owner": tD, "param": 0})["created"]
    m.call("auto_points_add", lane=lane, points=[{"tick": 0, "value": 0.6}, {"tick": 16 * Q, "value": 0.95}])
    m.call("track_set_mute", track=tK, on=True)  # no instrument: silent anyway
    audio = os.path.join(S.out, "audio")
    os.makedirs(audio, exist_ok=True)

    def proj():
        return S.m.call("project_get")

    def settle(timeout=3.0):
        """Wait until the UI's queued edits are applied (the revision stops changing)."""
        last, t0, same = None, time.time(), 0
        while time.time() - t0 < timeout:
            r = S.m.call("project_get").get("revision")
            same = same + 1 if r == last else 0
            if same >= 2:
                return
            last = r
            time.sleep(0.08)

    def track(t, pj=None):
        return next(x for x in (pj or proj())["tracks"] if x["id"] == t)

    def clips(t, pj=None):
        return sorted(track(t, pj).get("clips", []), key=lambda c: c["start"])

    def pieces(t, pj=None):
        return [(c["start"] / Q, c["length"] / Q, c["offset"]) for c in clips(t, pj)]

    def node(suffix, tree=None):
        tree = tree or S.tree()
        return next((n for i, n in tree.items() if i.endswith(suffix)), None)

    def sel():
        return (S.tree().get("arrangement.selection") or {}).get("value") or {}

    def render(name, keep=True, beats=24):
        f = os.path.join(S.scratch, name + ".wav")
        m.call("render_offline", start=0, end=beats * Q, path=f)
        _, ch = read_wav(f)
        x = mono(ch)
        if keep:
            shutil.copy(f, os.path.join(audio, name + ".wav"))
        time.sleep(0.2)
        return x

    def undo(n=1):
        for _ in range(n):
            S.m.call("project_undo")
        settle()

    def redo(n=1):
        for _ in range(n):
            S.m.call("project_redo")
        settle()

    n_stems = [0]

    def stems(beats=24):
        """Post-fader stems (volume automation included) of Drums, Bass, Perc, 32-bit float,
        without touching the project (mute toggles would be undo steps)."""
        n_stems[0] += 1
        d = os.path.join(S.scratch, f"stems{n_stems[0]}")
        S.m.call("export_stems", dir=d, tracks=[tD, tB, tP], start=0, end=beats * Q, format="wav32f", dither=False)
        t0 = time.time()
        while time.time() - t0 < 60:
            fs = [f for f in (os.listdir(d) if os.path.isdir(d) else []) if f.endswith(".wav")]
            if len(fs) == 3 and S.m.call("status_get").get("job") in (None, {}, ""):
                break
            time.sleep(0.2)
        time.sleep(0.3)
        out = {}
        for f in sorted(os.listdir(d)):
            if f.endswith(".wav"):
                _, ch = read_wav(os.path.join(d, f))
                out[f.split(" ", 1)[1][:-4]] = mono(ch)
        return out

    geo = {}

    def refresh():
        t = S.tree()
        rows = {}
        for tid in (tD, tB, tK, tP):
            h = node(f"arrangement.track.{tid}.header", t)
            if h:
                rows[tid] = h["bounds"]
        n = node(f".clip.{cD}", t)
        if n is None:
            m.call("ui_key", key="w")
            time.sleep(0.2)
            t = S.tree()
            n = node(f".clip.{cD}", t)
        c = next(x for x in clips(tD) if x["id"] == cD)
        per_q = n["bounds"][2] / (c["length"] / Q)
        geo.update(per_q=per_q, x0=n["bounds"][0] - (c["start"] / Q) * per_q, h=n["bounds"][3])
        for tid, b in rows.items():
            geo[tid] = b[1]

    def bx(beat):
        return geo["x0"] + beat * geo["per_q"] + 0.5

    def ybody(tid):
        return geo[tid] + geo["h"] * 0.7

    def ytitle(tid):
        return geo[tid] + 5

    def drag_sel(b0, b1, t0, t1):
        refresh()
        m.call("ui_drag", **{"from": {"x": bx(b0 + 0.2), "y": ybody(t0)}, "to": {"x": bx(b1 - 0.2), "y": ybody(t1)}})
        settle()

    def empty_click():
        refresh()
        m.call("ui_click", x=bx(2), y=geo[tP] + 3 * geo["h"])
        time.sleep(0.1)

    def keys(k, n, **mods):
        for _ in range(n):
            S.m.call("ui_key", key=k, **mods)
            settle()

    time.sleep(0.3)
    m.call("ui_click", x=200, y=860)  # empty space under the tracks: focus the arrangement
    m.call("ui_key", key="w")
    m.call("ui_key", key="h")
    time.sleep(0.3)
    refresh()
    S.data["geo"] = {str(k): v for k, v in geo.items()}
    S.shot("song")
    p0 = strip(proj())
    base = render("00-before")
    st0 = stems()
    drums0, bass0, perc0 = st0["Drums"], st0["Bass"], st0["Perc"]
    db0 = [x + y for x, y in zip(drums0, bass0)]  # section 1 compares Drums + Bass (Perc is section 3's)
    S.check("setup", "render.audible", peak(base) > 0.1 and peak(seg(base, 16, 24)) < 1e-4, f"peak {peak(base):.3f}, 16..24 beats silent")

    # ------------------------------------------------------------ 1. → on a range with clips, MIDI, automation
    drag_sel(5, 7, tD, tK)
    s = sel()
    g = s.get("grid_ticks") or Q
    S.check("range →", "selection.three_tracks", (s.get("start"), s.get("end")) == (5 * Q, 7 * Q) and sorted(s.get("tracks", [])) == sorted([tD, tB, tK]), f"{s.get('start', 0) / Q:g}..{s.get('end', 0) / Q:g} beats on {s.get('tracks')}, grid {g / Q:g} beat")
    S.shot("range-selected")
    presses = max(1, (3 * Q) // g)
    states = [strip(proj())]
    for _ in range(presses):
        m.call("ui_key", key="right")
        settle()
        states.append(strip(proj()))
    d = presses * g
    db = d / Q
    s2 = sel()
    S.check("range →", "selection.follows", (s2.get("start"), s2.get("end")) == (5 * Q + d, 7 * Q + d), f"selection {s2.get('start', 0) / Q:g}..{s2.get('end', 0) / Q:g} beats after {presses} × →")
    S.shot("range-moved")
    after = states[-1]
    for name, t, fo in (("Drums", tD, 0), ("Bass", tB, 0)):
        ps = pieces(t, after)
        want = [(0.0, 5.0, 0), (5.0 + db, 2.0, 5 * FPB), (7.0 + db, 9.0 - db, int((7 + db) * FPB))]
        S.check("range →", f"cut.{name.lower()}", ps == want, f"{name} pieces (start, length in beats, offset in frames): {ps}; expected {want}")
    # MIDI: pieces, and where each note plays
    kc = sorted(track(tK, after).get("midi_clips", []), key=lambda c: c["start"])
    plays = {}
    for c in kc:
        for n in (x for x in track(tK, after).get("notes", []) if x["clip"] == c["id"]):
            if c["offset"] <= n["tick"] < c["offset"] + c["length"]:
                plays[n["key"]] = (c["start"] + n["tick"] - c["offset"]) / Q
    want = {48 + k: k + 0.25 for k in range(16)}
    for k in (5, 6):
        want[48 + k] = k + 0.25 + db
    for k in range(7, int(7 + db)):
        want.pop(48 + k, None)  # covered by the moved part (D152)
    S.check("range →", "midi.notes_where_they_play", plays == want, f"MIDI pieces {[(c['start'] / Q, c['length'] / Q, c['offset'] / Q) for c in kc]}; note → beat {dict(sorted(plays.items()))}")
    pts = [x for x in track(tD, after).get("auto_points", []) if x["lane"] == lane]
    ramp = lambda b: 0.6 + 0.35 * min(b, 16) / 16  # noqa: E731
    errs = [abs(env_at(pts, b * Q) - ramp(b)) for b in (0, 2, 4.9, 7 + db, 12, 16)] + [abs(env_at(pts, (b + db) * Q) - ramp(b)) for b in (5, 5.5, 6, 6.9)]
    S.check("range →", "automation.cut_and_moved", max(errs) < 1e-4, f"volume envelope: outside the range as before, 5..7 beats now at {5 + db:g}..{7 + db:g} (max error {max(errs):.2e}); points {[(p['tick'] / Q, round(p['value'], 4)) for p in sorted(pts, key=lambda p: p['tick'])]}")
    xm = render("01-range-moved")
    stm = stems()
    xm_db = [x + y for x, y in zip(stm["Drums"], stm["Bass"])]
    d_left = diff_db(seg(xm_db, 0, 5), seg(db0, 0, 5))
    d_moved = diff_db(seg(xm_db, 5 + db, 7 + db), seg(db0, 5, 7))
    d_right = diff_db(seg(xm_db, 7 + db, 16), seg(db0, 7 + db, 16))
    S.check("range →", "render.moved_part_equals_original_shifted", d_moved < EXACT, f"render {5 + db:g}..{7 + db:g} beats vs the original 5..7: max |Δ| {fmt_db(d_moved)} dBFS")
    S.check("range →", "render.outside_unchanged", d_left < EXACT and d_right < EXACT, f"0..5 beats {fmt_db(d_left)} dBFS, {7 + db:g}..16 beats {fmt_db(d_right)} dBFS vs before")
    S.check("range →", "render.vacated_silent", peak(seg(xm_db, 5, 5 + db)) < 1e-4, f"5..{5 + db:g} beats peak {peak(seg(xm_db, 5, 5 + db)):.2e}")
    ok = True
    for k in range(presses, 0, -1):
        undo()
        ok = ok and strip(proj()) == states[k - 1]
    S.check("range →", "undo.one_step_per_press", ok and strip(proj()) == p0, f"{presses} × ⌘Z, each back to the state before its press")
    xu = render("tmp-undo", keep=False)
    S.check("range →", "undo.render_identical", diff_db(xu, base) < EXACT, f"render after undo vs before: {fmt_db(diff_db(xu, base))} dBFS")
    ok = True
    for k in range(1, presses + 1):
        redo()
        ok = ok and strip(proj()) == states[k]
    S.check("range →", "redo.exact", ok, f"{presses} × redo, each equal to the state after its press")
    xr = render("tmp-redo", keep=False)
    S.check("range →", "redo.render_identical", diff_db(xr, xm) < EXACT, f"render after redo vs after the move: {fmt_db(diff_db(xr, xm))} dBFS")
    moved_state = strip(proj())
    S.data["range_moved"] = {"drums": pieces(tD), "bass": pieces(tB), "auto": [(p["tick"] / Q, p["value"]) for p in pts]}
    undo(presses)
    empty_click()

    # ------------------------------------------------------------ 2. ↓ with automation (D151)
    drag_sel(2, 4, tD, tD)
    m.call("ui_key", key="down")
    settle()
    s3 = sel()
    bl = track(tB).get("auto_lanes", [])
    S.check("range ↓", "selection.on_bass", s3.get("tracks") == [tB], f"selection on {s3.get('tracks')}")
    bp = track(tB).get("auto_points", [])
    S.check("range ↓", "automation.lane_on_bass", len(bl) == 1 and bl[0]["addr"]["param"] == 0 and len(bp) > 0, f"Bass lanes: {[l['addr'] for l in bl]}, points (beat, value): {[(x['tick'] / Q, round(x['value'], 4)) for x in sorted(bp, key=lambda x: x['tick'])]}")
    S.shot("range-down")
    bass1 = stems()["Bass"]
    dm = diff_db(seg(bass1, 2, 4), seg(drums0, 2, 4))
    do = max(diff_db(seg(bass1, 0, 2), seg(bass0, 0, 2)), diff_db(seg(bass1, 4.02, 16), seg(bass0, 4.02, 16)))
    S.check("range ↓", "render.bass_plays_drums_at_drums_volume", dm < EXACT, f"Bass track 2..4 beats vs the Drums track's 2..4 before (audio and volume automation): {fmt_db(dm)} dBFS")
    S.check("range ↓", "render.bass_rest_unchanged", do < EXACT, f"Bass 0..2 and 4..16 beats vs before (its own volume outside the range): {fmt_db(do)} dBFS")
    undo()
    S.check("range ↓", "undo.one_step", strip(proj()) == p0, "one ⌘Z: back to the song as it was (the lane it made goes too)")
    empty_click()

    # ------------------------------------------------------------ 3. overlaps (D152, D144)
    def perc_title(beat):
        return {"x": bx(beat), "y": ytitle(tP)}

    refresh()
    m.call("ui_drag", **{"from": perc_title(0.5), "to": perc_title(6.5)})
    settle()
    a1 = strip(proj())
    ps = pieces(tP, a1)
    want = [(6.0, 4.0, 0), (10.0, 6.0, 2 * FPB)]
    S.check("overlap", "drag.partly_over", ps == want, f"Perc after dragging 0..4 to 6: {ps}; expected {want} (8..10 of the other clip deleted, 10..16 stays with its own audio)")
    S.shot("overlap-dragged")
    xo = render("03-overlap-dragged")
    xo_p = stems()["Perc"]
    S.check("overlap", "render.cover_plays_dragged_clip", diff_db(seg(xo_p, 6, 10), seg(perc0, 0, 4)) < EXACT and diff_db(seg(xo_p, 10.02, 16), seg(perc0, 10.02, 16)) < EXACT, f"Perc 6..10 = its 0..4 before ({fmt_db(diff_db(seg(xo_p, 6, 10), seg(perc0, 0, 4)))} dBFS); 10..16 unchanged ({fmt_db(diff_db(seg(xo_p, 10.02, 16), seg(perc0, 10.02, 16)))} dBFS)")
    refresh()
    m.call("ui_drag", **{"from": perc_title(6.5), "to": perc_title(0.5)})
    settle()
    ps = pieces(tP)
    S.check("overlap", "drag.away_no_restore", ps == [(0.0, 4.0, 0), (10.0, 6.0, 2 * FPB)], f"Perc after dragging it back to 0: {ps} (8..10 stays empty)")
    S.shot("overlap-moved-away")
    undo()
    S.check("overlap", "undo.restores_cover_state", strip(proj()) == a1, "⌘Z: the second drag undone in one step")
    undo()
    S.check("overlap", "undo.restores_covered_part", strip(proj()) == p0, "⌘Z again: the first drag and its cut undone in one step; the covered 8..10 is back")
    # fully inside: dropped onto 10..14 of 8..16 → 8..10 and 14..16 remain
    refresh()
    m.call("ui_drag", **{"from": perc_title(0.5), "to": perc_title(10.5)})
    settle()
    ps = pieces(tP)
    want = [(8.0, 2.0, 0), (10.0, 4.0, 0), (14.0, 2.0, 6 * FPB)]
    S.check("overlap", "drag.fully_inside", ps == want, f"Perc: {ps}; expected {want} (the two uncovered sides as separate clips)")
    S.shot("overlap-inside")
    undo()
    # a longer clip over a shorter one: the shorter goes entirely
    refresh()
    m.call("ui_drag", **{"from": perc_title(8.5), "to": perc_title(0.5)})
    settle()
    ps = pieces(tP)
    S.check("overlap", "drag.fully_covering", ps == [(0.0, 8.0, 0)], f"Perc after dropping 8..16 at 0: {ps} (0..4 deleted)")
    undo()
    S.check("overlap", "undo.back", strip(proj()) == p0, "⌘Z: back")
    # → on a selected clip onto the other
    refresh()
    m.call("ui_click", x=bx(1), y=ytitle(tP))
    n = max(1, (6 * Q) // g)
    keys("right", n)
    ps = pieces(tP)
    S.check("overlap", "arrows.partly_over", ps == [(6.0, 4.0, 0), (10.0, 6.0, 2 * FPB)], f"Perc after {n} × → on the 0..4 clip: {ps}")
    keys("left", n)
    ps = pieces(tP)
    S.check("overlap", "arrows.back_no_restore", ps == [(0.0, 4.0, 0), (10.0, 6.0, 2 * FPB)], f"after {n} × ←: {ps} (8..10 not restored)")
    undo(2 * n)
    S.check("overlap", "arrows.undo", strip(proj()) == p0, f"{2 * n} × ⌘Z: back")
    empty_click()
    # ⌥-drag copy onto 10..14
    refresh()
    m.call("ui_drag", **{"from": perc_title(0.5), "to": perc_title(10.5), "modifiers": {"alt": True}})
    settle()
    ps = pieces(tP)
    want = [(0.0, 4.0, 0), (8.0, 2.0, 0), (10.0, 4.0, 0), (14.0, 2.0, 6 * FPB)]
    S.check("overlap", "alt_copy.wins", ps == want, f"Perc after ⌥-dragging a copy onto 10: {ps}; expected {want}")
    S.shot("overlap-alt-copy")
    undo()
    S.check("overlap", "alt_copy.undo", strip(proj()) == p0, "⌘Z: back in one step")
    empty_click()

    # ------------------------------------------------------------ 4. empty space (D153)
    drag_sel(3, 8, tP, tP)
    m.call("ui_key", key="right")
    settle()
    ps = pieces(tP)
    S.check("empty space", "keys.only_material_replaces", ps == [(0.0, 3.0, 0), (4.0, 1.0, 3 * FPB), (8.0, 8.0, 0)], f"Perc after → on 3..8 (3..4 material, 4..8 empty): {ps}; the 8..16 clip stays whole")
    S.shot("empty-space-moved")
    xe = stems()["Perc"]
    S.check("empty space", "render.clip_under_empty_part_plays", diff_db(seg(xe, 8, 16), seg(perc0, 8, 16)) < EXACT, f"Perc 8..16 vs before: {fmt_db(diff_db(seg(xe, 8, 16), seg(perc0, 8, 16)))} dBFS")
    undo()
    empty_click()
    # the same as a drag of the range (2..6 dragged 4 beats later)
    drag_sel(2, 6, tP, tP)
    refresh()
    m.call("ui_drag", **{"from": {"x": bx(3), "y": ybody(tP)}, "to": {"x": bx(7), "y": ybody(tP)}})
    settle()
    ps = pieces(tP)
    S.check("empty space", "drag.only_material_replaces", ps == [(0.0, 2.0, 0), (6.0, 2.0, 2 * FPB), (8.0, 8.0, 0)], f"Perc after dragging the range 2..6 to 6..10: {ps}")
    undo()
    S.check("empty space", "undo.back", strip(proj()) == p0, "⌘Z: back")
    empty_click()

    # ------------------------------------------------------------ 5. save / reopen, crash backup
    drag_sel(5, 7, tD, tK)
    keys("right", presses)
    S.check("persist", "moved_again", strip(proj()) == moved_state, "the → move of section 1 again")
    song = os.path.join(S.scratch, "Moves.3daw")
    m.call("project_save", path=song)
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=30)
    S.proc, S.m, _ = launch_args(S.binary, S.home, ["--offscreen", "--prefs", prefs, "--project", song])
    m = S.m
    time.sleep(0.5)
    re = strip(m.call("project_get"))
    same = {k: v for k, v in re.items() if k not in ("name", "path", "folder")} == {k: v for k, v in moved_state.items() if k not in ("name", "path", "folder")}
    S.data["reopen_diff"] = diffs(moved_state, re)[:20]
    S.check("persist", "reopen.same_project", same, f"diff {S.data['reopen_diff'][:4]}; reopened {song}: {len(re.get('tracks', []))} tracks, Drums {[(c['start'] / Q, c['length'] / Q) for c in sorted(track(tD, re)['clips'], key=lambda c: c['start'])]}")
    xs = render("05-reopened")
    S.check("persist", "reopen.render_identical", diff_db(xs, xm) < EXACT, f"render after reopening vs right after the move: {fmt_db(diff_db(xs, xm))} dBFS")
    u = m.call("project_undo")
    S.check("persist", "reopen.undo_history", bool(u.get("undone")) and strip(m.call("project_get")) != re, f"⌘Z after reopening: {json.dumps(u)[:120]} (R27: the history is saved with the project)")
    m.call("project_redo")
    # crash backup: one more move, wait for the backup, SIGKILL, recover
    refresh()
    drag_sel(1, 2, tD, tD)
    m.call("ui_key", key="right")
    settle()
    want_state = strip(m.call("project_get"))
    t0 = time.time()
    st = {}
    while time.time() - t0 < 30:
        st = m.call("status_get")["project"]
        if st.get("backup_current"):
            break
        settle()
    S.check("persist", "backup.current", bool(st.get("backup_current")), f"backup written {time.time() - t0:.1f} s after the move")
    S.proc.send_signal(signal.SIGKILL)
    S.proc.wait(timeout=30)
    S.proc, S.m, _ = launch_args(S.binary, S.home, ["--offscreen", "--prefs", prefs])
    m = S.m
    t0 = time.time()
    offer = None
    while time.time() - t0 < 30:
        offer = m.call("status_get")["project"].get("offer")
        if offer:
            break
        settle()
    S.check("persist", "crash.offer", offer is not None, f"recovery offer: {json.dumps(offer)[:160]}")
    if offer:
        m.call("recovery_answer", recover=True)
        time.sleep(0.6)
        got = strip(m.call("project_get"))
        same = {k: v for k, v in got.items() if k not in ("name", "path", "folder")} == {k: v for k, v in want_state.items() if k not in ("name", "path", "folder")}
        S.check("persist", "crash.recovered_same", same, f"recovered project equals the state right before the kill ({len(got.get('tracks', []))} tracks)")
        u = m.call("project_undo")
        back = {k: v for k, v in strip(m.call("project_get")).items() if k not in ("name", "path", "folder")} == {k: v for k, v in moved_state.items() if k not in ("name", "path", "folder")}
        S.data["crash_undo_diff"] = diffs(moved_state, strip(m.call("project_get")))[:20]
        S.check("persist", "crash.undo_the_move", bool(u.get("undone")) and back, f"⌘Z after recovering undoes the last move in one step ({json.dumps(u)[:80]}; diff {S.data['crash_undo_diff'][:4]})")
    S.m = m


if __name__ == "__main__":
    sys.exit(main())
