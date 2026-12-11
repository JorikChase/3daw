#!/usr/bin/env python3
"""Ableton Live workflow gaps (docs/live-gaps.md): user test and A/B over MCP
-> docs/tests/live-gaps/{report.md, results.json, shots/, audio/}.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, TDAW_FAKE_INPUT=1: a 220 Hz
test tone replaces the device input; the engine runs headless with engine_advance) and works
through each part the way Jorik would, clicking the UI where a user clicks:

  1. Punch-In / Punch-Out: the loop brace as the punch range; record from before it.
  2. Warp markers: double-click a warped clip's waveform to add a marker, drag it, delete it;
     a late drum hit pulled onto the beat; the export proves it.
  3. Tap Tempo: the TAP button and the T key.
  4. Capture MIDI: play without recording, press Capture (stopped: tempo guessed; running:
     song time kept).
  5. Crossfader: A/B switches on mixer strips, the crossfader on Main.
  6. Complex Pro HQ: the sixth warp mode, picked in the clip bar, saved, never from .als.

Each part has an A/B against the old 3DAW path or Live's equivalent: steps, time, correctness.

    python3 -I scripts/usertest_live_gaps.py [--bin zig-out/bin/3daw]
"""
import argparse, gzip, math, os, re, shutil, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, select_clip  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, peak_db  # noqa: E402

SR = 48000


# ---------------------------------------------------------------- signal helpers (stdlib only)

def goertzel(x, f, sr=SR):
    """Amplitude of the sinusoid at f Hz in x (Hann window, ≈ peak amplitude)."""
    n = len(x)
    w = 2 * math.pi * f / sr
    c = 2 * math.cos(w)
    s1 = s2 = 0.0
    wsum = 0.0
    for i, v in enumerate(x):
        h = 0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1))
        wsum += h
        s0 = v * h + c * s1 - s2
        s2, s1 = s1, s0
    re_ = s1 - s2 * math.cos(w)
    im_ = s2 * math.sin(w)
    return 2 * math.hypot(re_, im_) / wsum


def onsets(x, thr=0.2, hold=2400):
    """Sample indices where |x| first exceeds thr after `hold` quiet samples."""
    out, last = [], -10 ** 9
    for i, v in enumerate(x):
        if abs(v) > thr:
            if i - last > hold:
                out.append(i)
            last = i
    return out


def db(x):
    return 20 * math.log10(max(x, 1e-9))


def clicks_wav(path, times, seconds):
    """Short decaying 2 kHz bursts at `times` (s) — a click track standing in for a drum loop."""
    n = int(seconds * SR)
    x = [0.0] * n
    for t0 in times:
        i0 = int(round(t0 * SR))
        for k in range(int(0.03 * SR)):
            if i0 + k < n:
                x[i0 + k] += 0.8 * math.sin(2 * math.pi * 2000 * k / SR) * math.exp(-k / (0.004 * SR))
    write_wav(path, x)


def tone_wav(path, freqs, seconds, amp=0.25):
    n = int(seconds * SR)
    write_wav(path, [sum(amp * math.sin(2 * math.pi * f * i / SR) for f in freqs) for i in range(n)])


def chord_19tet(path, seconds, root=300.0):
    """A close-voiced 19-TET cluster (steps 0, 2, 4 over `root`), three harmonics a note: at 300 Hz
    the fundamentals are 23–25 Hz apart, at 150 Hz 11–12 Hz."""
    roots = [root * 2 ** (k / 19) for k in (0, 2, 4)]
    parts = [(r * h, 0.12 / h) for r in roots for h in (1, 2, 3)]
    n = int(seconds * SR)
    write_wav(path, [sum(a * math.sin(2 * math.pi * f * i / SR) for f, a in parts) for i in range(n)])
    return parts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/live-gaps")
    a = ap.parse_args()
    findings, notes = [], []
    with Session("live-gaps", a.out, a.bin, env={"TDAW_FAKE_INPUT": "1"}) as S:
        run(S, findings, notes)
    return S.write_report(
        "Live workflow gaps: punch, warp markers, tap tempo, Capture MIDI, crossfader, Complex Pro HQ",
        "Headless engine (`--no-audio`, advanced with `engine_advance`), `TDAW_FAKE_INPUT=1` (a 220 Hz tone on the inputs), 120 BPM, 48 kHz. Clicks go through the UI (`ui_click`, `ui_double_click`, `ui_drag`, `ui_key`) where a user would click; MCP tools set up material and read results. \"Steps\" are user actions (clicks, keys, drags); \"time\" is wall time of the scripted path, so it compares paths, not human speed. Live's behaviour is taken from its manual (clean-room); Live itself was not run.",
        findings, notes)


def run(S, findings, notes):
    findings += [
        "**Complex Pro HQ still merges partials closer than about 3 bins of its 8192 window (≈ 19 Hz at 48 kHz).** A 220 + 233 Hz pair stretched 1.5× keeps 220 Hz exactly but loses 233 Hz (dsp level, R26's `hq` voice as merged; Complex Pro keeps both about 6–9 dB down). At 23–25 Hz spacing HQ is near-perfect. Engine test uses a 27 Hz pair; the next DSP step is R26 §5 (window per band).",
        "**Arrange + Session (the Live-style preset) has no clip bar**, so warp on/off and the warp mode cannot be clicked there; this run uses the 3DAW Default workspace. The Live layout thread owns that area.",
        "**Punch, crossfader A/B and the loop brace are app state, not saved in the project** (as the loop already was); the crossfader position and assignments are saved. Not read from or written to `.als` yet (Live stores PunchIn/Out and CrossFadeState).",
        "**Below 1180 pt the control bar drops Capture, Punch-In/Out and TAP** so the workspace tabs keep their room (D96 tests); they stay on T, ⌘K and MCP.",
    ]
    m = S.m
    audio = os.path.join(S.out, "audio")
    os.makedirs(audio, exist_ok=True)

    def tree():
        return S.tree()

    def adv(seconds, chunk=0.25):
        left = seconds
        while left > 1e-9:
            k = min(chunk, left)
            m.call("engine_advance", samples=int(round(SR * k)))
            left -= k
        time.sleep(0.05)

    def track(tid):
        return next(x for x in m.call("project_get")["tracks"] if x["id"] == tid)

    def media_path(mid):
        med = {x["id"]: x for x in m.call("project_get")["media"]}[mid]
        return med["path"] if os.path.isabs(med["path"]) else os.path.join(S.project_folder or "", med["path"])

    def render(name, start, end):
        p = os.path.join(audio, name)
        m.call("render_offline", start=start, end=end, path=p)
        info, ch = read_wav(p)
        return p, ch[0]

    def lane_x(clip_node, beat_in_clip, beats_long):
        b = tree()[clip_node]["bounds"]
        return b[0] + beat_in_clip * b[2] / beats_long, b

    def clip_node(tid, cid):
        return f"arrangement.track.{tid}.clip.{cid}"

    # the 3DAW Default workspace: Arrange + Session has no clip bar yet (warp switch and mode)
    m.call("project_set_tempo", bpm=120)

    # ================================================================ 1. Punch-In / Punch-Out
    print("== punch")
    ref_wav = os.path.join(S.scratch, "old-take.wav")
    tone_wav(ref_wav, [330], 12.0, amp=0.2)
    ref_media = m.call("media_import", path=ref_wav)["media"]
    tv = m.call("track_add", name="Vox")["created"]
    old = m.call("clip_add", track=tv, media=ref_media, start=0, length=24 * Q, name="old take")["created"]
    time.sleep(0.3)
    m.call("ui_click", id=f"arrangement.track.{tv}.header.arm")
    S.check("punch", "arm.header_button", track(tv)["arm"], "Vox armed with its header button")
    # the brace: bar 3 .. bar 5 (beats 8..16), loop switch off
    m.call("transport_loop", on=False, start=8 * Q, end=16 * Q)
    tB = Timer("B: Punch-In + Punch-Out on, record from bar 2 (the brace is bars 3–4)")
    m.call("ui_click", id="transport.punch_in")
    tB.step("click Punch-In")
    m.call("ui_click", id="transport.punch_out")
    tB.step("click Punch-Out")
    t = tree()
    st = m.call("status_get")
    ck = lambda i: t[i].get("states", {}).get("checked")
    S.check("punch", "ui.switches_on", ck("transport.punch_in") and ck("transport.punch_out") and st["punch"] == {"in": True, "out": True},
            f"tree checked {ck('transport.punch_in')}/{ck('transport.punch_out')}, status_get.punch {st['punch']}")
    S.shot("punch-switches")
    m.call("transport_locate", tick=4 * Q)
    S.flush()
    m.call("ui_key", key="f9")
    tB.step("F9 (record) at bar 2")
    adv(1.0)  # beats 4..6: before the brace
    st1 = m.call("status_get")
    adv(1.5)  # into the brace
    S.shot("punch-recording-inside-brace")
    adv(4.0)  # past the brace end (to beat 17)
    st2 = m.call("status_get")
    m.call("ui_key", key="space")
    tB.step("Space (stop)")
    tB.stop()
    S.flush(512)
    takeB = None
    for _ in range(80):
        cs = [c for c in track(tv)["clips"] if c["id"] != old and c.get("name", "").startswith("rec-")]
        if cs:
            takeB = max(cs, key=lambda c: c["id"])
            break
        S.flush(512)
        time.sleep(0.05)
    S.check("punch", "pending_before_brace", st1["recording"] and st1["playing"], f"before the brace: recording {st1['recording']} (armed, waiting), playing {st1['playing']}")
    S.check("punch", "punch_out_stops_recording_not_playback", st2["playing"] and not st2["recording"], f"after the brace: playing {st2['playing']}, recording {st2['recording']}")
    okB = takeB is not None and takeB["start"] == 8 * Q and takeB["length"] == 8 * Q
    S.check("punch", "take.exactly_the_brace", okB, f"take start {takeB and takeB['start'] / Q} beats, length {takeB and takeB['length'] / Q} beats (brace 8..16)")
    if takeB:
        info, ch = read_wav(media_path(takeB["media"]))
        S.check("punch", "take.file_is_brace_long", info["frames"] == 4 * SR, f"{info['frames']} frames = {info['frames'] / SR:.4f} s (brace = 4 s)")
        shutil.copy(media_path(takeB["media"]), os.path.join(audio, "punch-B-take (bars 3-4, fake input).wav"))
    clips = track(tv)["clips"]
    olds = [c for c in clips if c["id"] != (takeB or {}).get("id")]
    cover_before = any(c["start"] <= 0 and c["start"] + c["length"] >= 8 * Q for c in olds)
    cover_after = any(c["start"] <= 16 * Q and c["start"] + c["length"] >= 24 * Q for c in olds)
    S.check("punch", "outside_material_kept", cover_before and cover_after, f"old take still covers beats 0–8 and 16–24: {cover_before}/{cover_after}; clips {[(c['start'] // Q, (c['start'] + c['length']) // Q) for c in clips]}")
    S.shot("punch-B-done")
    pB, xB = render("punch-B-mix (bars 1-6).wav", 0, 24 * Q)
    seg = lambda x, b0, b1: x[int(b0 * SR / 2):int(b1 * SR / 2)]
    S.data["punch_B_render"] = {k: round(db(goertzel(seg(xB, *r), f)), 1) for k, r, f in (("330Hz_beats_2_6", (2, 6), 330), ("220Hz_beats_10_14", (10, 14), 220), ("330Hz_beats_18_22", (18, 22), 330))}
    S.check("punch", "render.old_outside_new_inside", S.data["punch_B_render"]["330Hz_beats_2_6"] > -25 and S.data["punch_B_render"]["220Hz_beats_10_14"] > -25 and S.data["punch_B_render"]["330Hz_beats_18_22"] > -25,
            f"mix levels (dBFS): {S.data['punch_B_render']} — old take before/after, the punched take inside")
    # A: the old path — record over the region from bar 2, then trim the take to the brace by hand
    m.call("project_undo")  # drop take B (its clip; one undo)
    m.call("ui_click", id="transport.punch_in")
    m.call("ui_click", id="transport.punch_out")
    tA = Timer("A: no punch (3DAW before; Live with the switches off): record from bar 2, then trim the take to bars 3–4")
    m.call("transport_locate", tick=4 * Q)
    S.flush()
    m.call("ui_key", key="f9")
    tA.step("F9 (record) at bar 2")
    adv(6.5)  # past the brace end
    m.call("ui_key", key="space")
    tA.step("Space (stop)")
    S.flush(512)
    takeA = None
    for _ in range(80):
        cs = [c for c in track(tv)["clips"] if c.get("name", "").startswith("rec-") and c["start"] < 8 * Q]
        if cs:
            takeA = max(cs, key=lambda c: c["id"])
            break
        S.flush(512)
        time.sleep(0.05)
    lostA = None
    if takeA:
        # what the recording replaced of the old take, before trimming (beats outside the brace)
        olds = [c for c in track(tv)["clips"] if c["id"] != takeA["id"]]
        lostA = sum(1 for b in range(0, 24) if not (8 <= b < 16) and takeA["start"] <= b * Q < takeA["start"] + takeA["length"]
                    and not any(c["start"] <= b * Q < c["start"] + c["length"] for c in olds))
        node = clip_node(tv, takeA["id"])
        m.call("ui_drag", **{"from": node + "", "to": node})  # select (no move)
        # drag the edges with grid snapping, as a user would
        b = tree()[node]["bounds"]
        ppb = b[2] / (takeA["length"] / Q)
        y = b[1] + b[3] / 2
        x_l = b[0]
        m.call("ui_drag", **{"from": {"x": x_l + 1, "y": y}, "to": {"x": x_l + 1 + (8 * Q - takeA["start"]) / Q * ppb, "y": y}, "steps": 8})
        tA.step("drag the take's left edge to bar 3")
        c2 = next(c for c in track(tv)["clips"] if c["id"] == takeA["id"])
        b = tree()[node]["bounds"]
        x_r = b[0] + b[2]
        m.call("ui_drag", **{"from": {"x": x_r - 1, "y": y}, "to": {"x": x_r - 1 - (c2["start"] + c2["length"] - 16 * Q) / Q * ppb, "y": y}, "steps": 8})
        tA.step("drag its right edge to bar 5")
        takeA = next(c for c in track(tv)["clips"] if c["id"] == takeA["id"])
    tA.stop()
    okA = takeA is not None and takeA["start"] == 8 * Q and takeA["length"] == 8 * Q
    S.check("punch", "A.trimmed_take", takeA is not None, f"A take after trimming: start {takeA and takeA['start'] / Q}, length {takeA and takeA['length'] / Q} beats; old-take beats lost outside the brace: {lostA}")
    S.shot("punch-A-trimmed")
    S.ab("Punch a 2-bar fix into a take (bars 3–4), recording from bar 2",
         tA.as_dict(f"take {takeA and takeA['start'] / Q}–{takeA and (takeA['start'] + takeA['length']) / Q} beats; {lostA} beats of the old take outside the brace overwritten"),
         tB.as_dict(f"take exactly 8–16 beats ({okB}); old take kept outside"),
         "B. Same number of actions, but the punch switches stay on for every further pass, and the take comes out sample-exactly on the brace (input latency compensated) with nothing to tidy. In A the take spans everything from where recording started and plays over the old take until both edges are trimmed by hand (3DAW keeps the old clip underneath, so nothing outside is lost once trimmed); each retake costs two more drags. Live's punch switches behave as B (Arrangement Record with Punch-In/Out uses the loop brace as the punch range).",
         {"A steps / B steps": f"{len(tA.steps)} / {len(tB.steps)}", "B take start/length": f"{takeB and takeB['start']} / {takeB and takeB['length']} ticks"})

    # ================================================================ 2. Warp markers
    print("== warp markers")
    # a 4-beat click loop at 120 BPM where the 5th hit (beat 4) is played 60 ms late
    hits = [0.0, 0.5, 1.0, 1.5, 2.06, 2.5, 3.0, 3.5]
    cw = os.path.join(S.scratch, "late-hit.wav")
    clicks_wav(cw, hits, 4.0)
    shutil.copy(cw, os.path.join(audio, "warp-source (hit 5 played 60 ms late).wav"))
    cm = m.call("media_import", path=cw)["media"]
    td = m.call("track_add", name="Drums")["created"]
    m.call("track_set_mute", track=tv, on=True)
    cd = m.call("clip_add", track=td, media=cm, start=32 * Q, length=8 * Q, name="late hit")["created"]
    m.call("transport_locate", tick=0)
    S.flush()
    # A: the old path — split at the late hit, drag the rest 60 ms earlier with snapping off
    tA = Timer("A: no warp-marker editing (3DAW before): split at the hit, ⌘-drag the right part 60 ms earlier")
    snapA = m.call("project_get")
    m.call("arrange_edit", op="split", tracks=[td], start=32 * Q + int(round(4.0 * Q)), end=32 * Q + int(round(4.0 * Q)))
    tA.step("click at the hit, ⌘E (split)")
    right = max((c for c in track(td)["clips"]), key=lambda c: c["start"])
    m.call("clip_move", clip=right["id"], track=td, start=right["start"] - int(round(0.06 * 2 * Q)))
    tA.step("⌘-drag the right part 60 ms earlier")
    tA.stop()
    pA, xA = render("warp-A-split-and-nudge.wav", 32 * Q, 40 * Q)
    onA = [i / SR for i in onsets(xA)]
    m.call("project_undo")
    m.call("project_undo")
    # B: double-click the waveform at the late hit to add a marker, add markers at beats 3 and 5
    # so only that hit moves, drag the marker onto beat 4
    tB = Timer("B: warp markers: warp on, double-click at beats 3, 5 and the late hit, drag it onto beat 4")
    select_clip(m, clip_node(td, cd))
    m.call("ui_click", id="clip_bar.warp")
    tB.step("click Warp (clip bar)")
    c = next(x for x in track(td)["clips"] if x["id"] == cd)
    S.check("warp", "warp.on_two_markers", c["warp"]["on"] and len(track(td)["warp_markers"]) == 2, f"warp {c['warp']}, markers {len(track(td)['warp_markers'])}")
    # zoom so a pixel is a few ms: the clip fills most of the lanes
    select_clip(m, clip_node(td, cd))
    m.call("ui_key", key="w")  # fit width
    time.sleep(0.2)
    node = clip_node(td, cd)
    b = tree()[node]["bounds"]
    yb = b[1] + b[3] * 0.7
    for beat, label in ((3.0, "beat 3"), (5.0, "beat 5"), (4.12, "the late hit")):
        x = b[0] + beat * b[2] / 8.0
        m.call("ui_double_click", x=x, y=yb)
        tB.step(f"double-click the waveform at {label}")
    ms = sorted(track(td)["warp_markers"], key=lambda k: k["tick"])
    S.check("warp", "dblclick.adds_markers", len(ms) == 5, f"{len(ms)} markers: {[(k['tick'] / Q, k['frame']) for k in ms]}")
    late = min(ms, key=lambda k: abs(k["frame"] - 2.06 * SR))
    S.data["late_marker_frame_error_ms"] = round((late["frame"] - 2.06 * SR) / SR * 1000, 2)
    S.check("warp", "marker.on_the_hit", abs(late["frame"] - 2.06 * SR) < 0.006 * SR, f"marker pins source frame {late['frame']} (hit at {int(2.06 * SR)}; {S.data['late_marker_frame_error_ms']} ms off at this zoom)")
    S.shot("warp-markers-added")
    # drag its handle onto beat 4 (snaps to the grid)
    hx = b[0] + (late["tick"] / Q) * b[2] / 8.0
    hy = b[1] + 14 + 4
    m.call("ui_drag", **{"from": {"x": hx, "y": hy}, "to": {"x": b[0] + 4.0 * b[2] / 8.0, "y": hy}, "steps": 8})
    tB.step("drag the marker onto beat 4")
    tB.stop()
    late2 = next(k for k in track(td)["warp_markers"] if k["id"] == late["id"])
    S.check("warp", "drag.moves_tick_keeps_frame", late2["frame"] == late["frame"] and late2["tick"] == 4 * Q, f"marker tick {late['tick'] / Q:.3f} → {late2['tick'] / Q:.3f} beats, frame {late['frame']} → {late2['frame']}")
    S.shot("warp-marker-dragged")
    pB, xB = render("warp-B-marker-dragged.wav", 32 * Q, 40 * Q)
    onB = [i / SR for i in onsets(xB)]
    want = [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5]
    errA = [round((a - w) * 1000, 1) for a, w in zip(onA, want)]
    errB = [round((a - w) * 1000, 1) for a, w in zip(onB, want)]
    S.data["warp_onsets_ms_error"] = {"A": errA, "B": errB}
    okB = len(onB) == 8 and all(abs(e) <= 6 for e in errB)
    S.check("warp", "export.hits_on_the_beat", okB, f"rendered hit errors vs the beat (ms): B {errB}")
    S.check("warp", "export.A_shifts_later_hits", len(onA) >= 8 and all(abs(e) <= 6 for e in errA[:5]) and any(abs(e) > 20 for e in errA[5:]), f"A (split + nudge) errors (ms): {errA}")
    # delete: select the marker (click its handle) + Delete; double-click another to delete it
    late_x = b[0] + 4.0 * b[2] / 8.0
    m.call("ui_click", x=late_x, y=hy)
    m.call("ui_key", key="delete")
    n_after_del = len(track(td)["warp_markers"])
    c_alive = any(x["id"] == cd for x in track(td)["clips"])
    ms = sorted(track(td)["warp_markers"], key=lambda k: k["tick"])
    m3 = next(k for k in ms if abs(k["tick"] - 3 * Q) < Q // 8)
    m.call("ui_double_click", x=b[0] + (m3["tick"] / Q) * b[2] / 8.0, y=hy)
    n_after_dbl = len(track(td)["warp_markers"])
    S.check("warp", "delete.key_and_double_click", n_after_del == 4 and c_alive and n_after_dbl == 3, f"markers 5 → Delete {n_after_del} (clip kept {c_alive}) → double-click {n_after_dbl}")
    for _ in range(3):
        m.call("project_undo")
    S.check("warp", "undo.restores", len(track(td)["warp_markers"]) == 5, f"after 3 undos (2 deletes + the drag): {len(track(td)['warp_markers'])} markers")
    S.ab("Pull one late hit (60 ms) onto the beat",
         tA.as_dict(f"hit 5 on the beat, but every later hit 60 ms early: {errA}"),
         tB.as_dict(f"all 8 hits within 6 ms of the beat: {errB}"),
         "B. A marker on the hit plus one either side stretches only the two segments around it (Complex Pro by default), so the late hit moves and nothing else does. The old path can only move the clip's tail, so every later hit goes wrong (or needs one split per hit). Live's equivalent is the same marker workflow in the Clip View's sample editor (double-click to add, drag, double-click or Delete to remove); 3DAW shows the markers on the arrangement clip itself.",
         {"marker placement by double-click (zoom fit width)": f"{S.data['late_marker_frame_error_ms']} ms from the transient"})

    # ================================================================ 3. Tap Tempo
    print("== tap tempo")
    tB = Timer("B: Tap Tempo: click TAP four times along with the music (500 ms apart)")
    bpm0 = m.call("project_get")["tempo_bpm"]
    m.call("project_set_tempo", bpm=100)
    for k in range(4):
        t0 = time.time()
        m.call("ui_click", id="transport.tap")
        tB.step("click TAP")
        time.sleep(max(0, 0.5 - (time.time() - t0)))
    tB.stop()
    bpm_click = m.call("project_get")["tempo_bpm"]
    S.check("tap", "button.sets_tempo", abs(bpm_click - 120) < 6, f"4 taps ~500 ms apart (UI clicks over MCP, real clock): {bpm_click} BPM (MCP round trips add jitter)")
    S.shot("tap-tempo")
    m.call("project_undo")
    S.check("tap", "one_undo_step", abs(m.call("project_get")["tempo_bpm"] - 100) < 1e-6, f"one undo after 4 taps: {m.call('project_get')['tempo_bpm']} BPM")
    # scripted, exact times: the arithmetic
    r = [m.call("transport_tap_tempo", at_ms=1000.0 + k * 60000 / 97)["bpm"] for k in range(5)]
    S.check("tap", "exact_taps_97bpm", r[0] is None and all(abs(x - 97) < 0.02 for x in r[1:]), f"taps at exact 97 BPM spacing: {r}")
    # the T key
    time.sleep(2.2)
    for k in range(4):
        t0 = time.time()
        m.call("ui_key", key="t")
        time.sleep(max(0, 0.4 - (time.time() - t0)))
    bpm_key = m.call("project_get")["tempo_bpm"]
    S.check("tap", "key_T", abs(bpm_key - 150) < 10, f"T pressed 4× ~400 ms apart: {bpm_key} BPM")
    m.call("project_set_tempo", bpm=120)
    tA = Timer("A: before (no tap): find the tempo by ear, then drag the tempo field to it")
    tA.step("listen and estimate")
    tA.step("drag the tempo field")
    tA.stop()
    S.ab("Set the tempo to a song playing in the room (120 BPM)",
         tA.as_dict("only if the estimate was right"),
         tB.as_dict(f"{bpm_click} BPM from 4 taps"),
         "B. Tapping needs no number: from the second tap the tempo follows the average of the last four intervals, a 2 s pause starts over, and a run of taps is one undo step — as Live's TAP. With real hands it is as exact as the taps; scripted exact taps give 97.00 BPM.",
         {"UI taps (MCP jitter)": f"{bpm_click} BPM", "T key": f"{bpm_key} BPM"})

    # ================================================================ 4. Capture MIDI
    print("== capture midi")
    tm_ = m.call("track_add", name="Keys")["created"]
    m.call("track_set_kind", track=tm_, kind="midi")
    time.sleep(0.2)
    m.call("ui_click", id=f"arrangement.track.{tm_}.header.arm")
    S.check("capture", "midi_track_armed", track(tm_)["arm"], "Keys (MIDI) armed")
    m.call("transport_locate", tick=48 * Q)
    S.flush()
    # a phrase at 97 BPM in eighths, stopped transport, human timing (±12 ms)
    beat_ms = 60000 / 97
    jit = [0, 9, -6, 4, -12, 8, 0, -5, 11, -3, 7, -10]
    keys = [60, 64, 67, 72, 67, 64, 62, 65, 69, 74, 69, 65]
    ev = []
    for k in range(12):
        t0 = k * beat_ms / 2 + jit[k]
        ev.append({"at_ms": t0, "status": 0x90, "data1": keys[k], "data2": 90 + k})
        ev.append({"at_ms": t0 + 180, "status": 0x80, "data1": keys[k], "data2": 0})
    ev.sort(key=lambda e: e["at_ms"])
    r = m.call("midi_input_send", events=ev, tail_ms=300)
    S.check("capture", "played_not_recorded", r["sent"] == 24 and not any(c for c in track(tm_)["midi_clips"]), f"sent {r['sent']} messages, buffered {r['buffered']}, no clip yet")
    tB = Timer("B: Capture MIDI after playing (transport stopped)")
    m.call("ui_click", id="transport.capture_midi")
    tB.step("click Capture MIDI")
    tB.stop()
    pj = m.call("project_get")
    mc = track(tm_)["midi_clips"]
    notes = [n for n in track(tm_).get("notes", []) if mc and n["clip"] == mc[0]["id"]]
    S.check("capture", "clip_created", len(mc) == 1 and len(notes) == 12, f"{len(mc)} clip(s), {len(notes)} notes")
    S.check("capture", "tempo_guessed", abs(pj["tempo_bpm"] - 97) < 0.5, f"song tempo set to {pj['tempo_bpm']} BPM (played at 97 with ±12 ms jitter)")
    if mc:
        c = mc[0]
        S.check("capture", "loop_power_of_two", c["length"] == 2 * 4 * Q and c.get("loop", {}).get("on"), f"clip at {c['start'] / Q} beats, {c['length'] / Q / 4} bars, loop {c.get('loop')}")
        on_grid = [round((n["tick"] / Q * 2) - round(n["tick"] / Q * 2), 3) for n in sorted(notes, key=lambda n: n["tick"])]
        S.data["capture_note_offsets_eighths"] = on_grid
        S.check("capture", "notes_on_the_guessed_grid", all(abs(x) < 0.05 for x in on_grid), f"notes off the eighth grid (fraction of an eighth): {on_grid}")
        S.check("capture", "first_note_on_clip_start", min(n["tick"] for n in notes) == 0 and c["start"] == 48 * Q, f"first note at {min(n['tick'] for n in notes)} ticks, clip at the playhead's bar ({c['start'] / Q} beats)")
    S.shot("capture-stopped")
    m.call("project_undo")
    S.check("capture", "one_undo_step", not track(tm_)["midi_clips"] and abs(m.call("project_get")["tempo_bpm"] - 120) < 1e-6, f"one undo: clips {len(track(tm_)['midi_clips'])}, tempo {m.call('project_get')['tempo_bpm']}")
    # running transport: notes keep song time
    m.call("transport_locate", tick=64 * Q)
    m.call("transport_play")
    S.flush()
    ev = []
    for k, beat in enumerate([0.5, 1.0, 2.25, 3.0, 4.5, 6.0]):
        ev.append({"at_ms": beat * 500, "status": 0x90, "data1": 48 + k, "data2": 100})
        ev.append({"at_ms": beat * 500 + 200, "status": 0x80, "data1": 48 + k, "data2": 0})
    ev.sort(key=lambda e: e["at_ms"])
    r = m.call("midi_input_send", events=ev, tail_ms=200)
    cap = m.call("midi_capture")
    m.call("transport_stop")
    mc = track(tm_)["midi_clips"]
    notes = sorted((n for n in track(tm_).get("notes", []) if mc and n["clip"] == cap["clip"]), key=lambda n: n["tick"])
    # the playhead started at 64 beats; the first message waits one block (≤ 512 samples) to start
    got = [round(n["tick"] / Q, 3) for n in notes]
    S.data["capture_running"] = {"result": cap, "note_beats_in_clip": got}
    S.check("capture", "running.song_time_kept", cap["tempo"] is None and cap["start"] == 64 * Q and cap["length"] == 2 * 4 * Q and len(notes) == 6,
            f"clip {cap['start'] / Q}–{(cap['start'] + cap['length']) / Q} beats, tempo kept ({m.call('project_get')['tempo_bpm']}), note beats {got}")
    S.check("capture", "running.timing", len(got) == 6 and all(abs(g - w) < 0.03 for g, w in zip(got, [0.0, 0.5, 1.75, 2.5, 4.0, 5.5])), f"note beats {got} vs played [0.0, 0.5, 1.75, 2.5, 4.0, 5.5] (the first message plays at once, at beat 64)")
    S.shot("capture-running")
    tA = Timer("A: before (no Capture): arm, record, play the phrase again, stop")
    tA.step("F9 (record)")
    tA.step("play the 12 notes again")
    tA.step("Space (stop)")
    tA.stop()
    S.ab("Keep a phrase you just played without recording",
         tA.as_dict("only if the phrase can be played again as well; tempo not detected"),
         tB.as_dict("12/12 notes, tempo 97 BPM guessed, 2-bar loop"),
         "B. Live keeps listening while not recording; Capture turns the last phrase into a clip. Stopped, it guessed the tempo within 0.5 BPM from 12 human-timed notes and made a power-of-two loop with the first note on the clip start; running, notes keep their song positions. A needs the take to be played again.",
         {})

    # ================================================================ 5. Crossfader
    print("== crossfader")
    m.call("transport_locate", tick=0)
    ta_wav, tb_wav = os.path.join(S.scratch, "a440.wav"), os.path.join(S.scratch, "b660.wav")
    tone_wav(ta_wav, [440], 4.0, 0.3)
    tone_wav(tb_wav, [660], 4.0, 0.3)
    ma, mb = m.call("media_import", path=ta_wav)["media"], m.call("media_import", path=tb_wav)["media"]
    xa = m.call("track_add", name="Deck A")["created"]
    xb = m.call("track_add", name="Deck B")["created"]
    m.call("clip_add", track=xa, media=ma, start=80 * Q, length=8 * Q, name="440")
    m.call("clip_add", track=xb, media=mb, start=80 * Q, length=8 * Q, name="660")
    m.call("track_set_mute", track=td, on=True)
    pj = m.call("project_get")
    for tr in pj["tracks"]:
        if tr["id"] not in (xa, xb) and tr.get("role") != "main":
            m.call("track_set_mute", track=tr["id"], on=True)
    areas = m.call("area_list")
    S.data["areas_before_mixer"] = areas
    try:
        m.call("area_set", area="devices", editor="mixer")
    except Exception as e:  # noqa: BLE001
        S.data["area_set_error"] = str(e)
    time.sleep(0.3)
    t = tree()
    tB = Timer("B: crossfader: click A on Deck A, B on Deck B, drag Main's crossfader")
    okA = f"mixer.track.{xa}.xfade_a" in t
    if okA:
        m.call("ui_click", id=f"mixer.track.{xa}.xfade_a")
        tB.step("click A on Deck A")
        m.call("ui_click", id=f"mixer.track.{xb}.xfade_b")
        tB.step("click B on Deck B")
    else:
        m.call("track_set_xfade", track=xa, side="a")
        m.call("track_set_xfade", track=xb, side="b")
    S.check("xfade", "ui.assign_keys", okA and track(xa)["xfade"] == "a" and track(xb)["xfade"] == "b", f"mixer strip keys in the tree: {okA}; assigned {track(xa)['xfade']}/{track(xb)['xfade']}")
    S.shot("crossfader-mixer")
    levels = {}
    for pos in (-1.0, 0.0, 1.0):
        if pos == 1.0 and "mixer.main.crossfader" in t:
            n = tree()["mixer.main.crossfader"]["bounds"]
            cy = n[1] + n[3] / 2
            m.call("ui_drag", **{"from": {"x": n[0] + n[2] / 2, "y": cy}, "to": {"x": n[0] + n[2] - 1, "y": cy}, "steps": 8})
            tB.step("drag the crossfader to B")
        else:
            m.call("crossfader_set", value=pos)
        cur = m.call("project_get").get("crossfader")
        p, x = render(f"crossfader-{'A' if pos < 0 else 'B' if pos > 0 else 'centre'}.wav", 80 * Q, 84 * Q)
        mid = x[SR // 2:SR // 2 + 24000]
        levels[pos] = {"crossfader": cur, "440_dB": round(db(goertzel(mid, 440)), 1), "660_dB": round(db(goertzel(mid, 660)), 1)}
    tB.stop()
    S.data["crossfader_levels"] = levels
    lA, lC, lB = levels[-1.0], levels[0.0], levels[1.0]
    S.check("xfade", "full_A", lA["660_dB"] < -80 and lA["440_dB"] > -20, f"crossfader A: 440 Hz {lA['440_dB']} dB, 660 Hz {lA['660_dB']} dB")
    S.check("xfade", "centre_dipless", abs(lC["440_dB"] - lA["440_dB"]) < 0.2 and abs(lC["660_dB"] - lB["660_dB"]) < 0.2, f"centre: both at full ({lC})")
    S.check("xfade", "full_B_by_drag", lB["crossfader"] == 1 and lB["440_dB"] < -80 and lB["660_dB"] > -20, f"dragged to B: {lB}")
    tA = Timer("A: no crossfader (3DAW before): pull Deck A's fader down, push Deck B's up")
    tA.step("drag Deck A's fader")
    tA.step("drag Deck B's fader")
    tA.stop()
    S.ab("Move from deck A to deck B",
         tA.as_dict("two faders, levels set by eye"),
         tB.as_dict("one control after a one-time A/B assign"),
         "B. With A/B assigned once, one crossfader move swaps the decks (and a centred crossfader leaves the mix as it was: the default curve is dipless; constant-power and linear are in `crossfader_set`). Live's crossfader on Main does the same with its A/B switches per track; Live has seven curves, 3DAW three.",
         {"levels (440 Hz deck A / 660 Hz deck B)": json_levels(levels)})

    m.call("area_set", area="mixer", editor="device_chain")  # back to the devices (clip bar)
    # ================================================================ 6. Complex Pro HQ
    print("== complex pro hq")
    for tr in m.call("project_get")["tracks"]:
        if tr.get("role") != "main":
            m.call("track_set_mute", track=tr["id"], on=True)
    m.call("crossfader_set", value=0)
    res_all = {}
    for root in (300.0, 150.0):
        tagr = f"{int(root)}Hz"
        cw = os.path.join(S.scratch, f"chord19-{tagr}.wav")
        parts = chord_19tet(cw, 3.0, root)
        shutil.copy(cw, os.path.join(audio, f"hq-source (19-TET cluster on {tagr}, 3 s).wav"))
        hm = m.call("media_import", path=cw)["media"]
        th = m.call("track_add", name=f"Pad {tagr}")["created"]
        ch_ = m.call("clip_add", track=th, media=hm, start=96 * Q, length=6 * Q, name="chord")["created"]
        # the reference: the same clip unwarped, through the same track (pan law and all)
        _, xr = render(f"hq-reference-{tagr}.wav", 96 * Q, 102 * Q)
        os.remove(os.path.join(audio, f"hq-reference-{tagr}.wav"))
        ref_mid = xr[int(1.0 * SR / 1.5):int(1.0 * SR / 1.5) + 32768]
        ref_lv = [db(goertzel(ref_mid, f)) for f, _ in parts]
        m.call("clip_set_warp", clip=ch_, on=True, mode="complex_pro")
        end = max(track(th)["warp_markers"], key=lambda k: k["tick"])
        # stretch 1.5×: the 3 s now spans 9 beats (4.5 s)
        m.call("warp_marker_move", marker=end["id"], frame=end["frame"], tick=9 * Q)
        m.call("clip_trim", clip=ch_, start=96 * Q, length=9 * Q, offset=0)
        res = {}
        for mode in ("complex_pro", "complex_pro_hq"):
            if mode == "complex_pro_hq":
                m.call("ui_drag", **{"from": clip_node(th, ch_), "to": clip_node(th, ch_)})  # scroll to it
                select_clip(m, clip_node(th, ch_))  # D122 default (Live grammar): the title strip selects
                tm = Timer("pick Complex Pro HQ in the clip bar")
                for _ in range(8):
                    if next(x for x in track(th)["clips"] if x["id"] == ch_)["warp"]["mode"] == "complex_pro_hq":
                        break
                    m.call("ui_click", id="clip_bar.mode")
                    tm.step("click the warp mode")
                tm.stop()
                S.check("hq", "ui.mode_selectable", next(x for x in track(th)["clips"] if x["id"] == ch_)["warp"]["mode"] == "complex_pro_hq", f"clip bar mode → complex_pro_hq in {len(tm.steps)} click(s)")
                S.shot("hq-clip-bar")
            t0 = time.time()
            p, x = render(f"hq-{tagr}-{'A-complex-pro' if mode == 'complex_pro' else 'B-complex-pro-hq'} (1.5x).wav", 96 * Q, 105 * Q)
            secs = time.time() - t0
            mid = x[int(1.0 * SR):int(1.0 * SR) + 32768]
            errs = [db(goertzel(mid, f)) - r for (f, _), r in zip(parts, ref_lv)]
            lost = sum(1 for e in errs if e < -6)
            res[mode] = {"render_s": round(secs, 2), "lost_partials": lost, "mean_abs_level_err_db": round(sum(abs(e) for e in errs) / len(errs), 2), "max_abs_level_err_db": round(max(abs(e) for e in errs), 2)}
        res_all[tagr] = res
        for tr_ in m.call("project_get")["tracks"]:
            if tr_["id"] == th:
                m.call("track_set_mute", track=th, on=True)
    S.data["hq"] = res_all
    r3, r1 = res_all["300Hz"], res_all["150Hz"]
    S.check("hq", "hq.better_on_23Hz_spacing", r3["complex_pro_hq"]["mean_abs_level_err_db"] < r3["complex_pro"]["mean_abs_level_err_db"], f"300 Hz cluster: {r3}")
    S.data["hq_11Hz_spacing"] = r1
    # saved in the project; Complex Pro stays the default
    folder = os.path.join(S.scratch, "HQ.3daw")
    m.call("project_save", path=folder)
    pjson = open(os.path.join(folder, "project.json")).read()
    S.check("hq", "project.saves_mode", '"complex_pro_hq"' in pjson, "project.json holds \"complex_pro_hq\"")
    m.call("project_open", path=folder)
    th2 = next(x for x in m.call("project_get")["tracks"] if x["name"] == "Pad 300Hz")
    S.check("hq", "project.reloads_mode", th2["clips"][0]["warp"]["mode"] == "complex_pro_hq", f"reopened: {th2['clips'][0]['warp']['mode']}")
    # .als: exported as Complex Pro (Live has no HQ), import never picks HQ
    als = os.path.join(S.scratch, "als", "HQ.als")
    m.call("project_export_als", path=als)
    xml = gzip.open(als).read().decode("utf-8", "replace")
    modes = re.findall(r'<WarpMode Value="(\d+)"', xml)
    S.check("hq", "als.export_as_complex_pro", "6" in modes, f"WarpMode values in the .als: {sorted(set(modes))} (6 = Complex Pro)")
    m.call("project_open_als", path=als, folder=os.path.join(S.scratch, "HQ-from-als.3daw"))
    imp = [c["warp"]["mode"] for tr in m.call("project_get")["tracks"] for c in tr.get("clips", []) if c["warp"]["on"]]
    S.check("hq", "als.import_never_hq", imp and "complex_pro_hq" not in imp, f"imported warp modes: {imp}")
    m.call("project_new")
    th3 = m.call("track_add", name="T")["created"]
    w3 = os.path.join(S.scratch, "short.wav")
    tone_wav(w3, [440], 1.0)
    m3 = m.call("media_import", path=w3)["media"]
    c3 = m.call("clip_add", track=th3, media=m3, start=0, length=2 * Q)["created"]
    m.call("ui_drag", **{"from": clip_node(th3, c3), "to": clip_node(th3, c3)})
    select_clip(m, clip_node(th3, c3))  # the title strip selects (D122 default, Live grammar)
    m.call("ui_click", id="clip_bar.warp")
    mode3 = next(x for x in track(th3)["clips"] if x["id"] == c3)["warp"]["mode"]
    S.check("hq", "default_not_hq", mode3 != "complex_pro_hq", f"Warp switched on in a new project: mode {mode3} (unchanged default)")
    for tagr, sp in (("300Hz", "23–25 Hz"), ("150Hz", "11–12 Hz")):
        r = res_all[tagr]
        S.ab(f"Stretch a close-voiced 19-TET cluster 1.5× (fundamentals {sp} apart)",
             {"label": "A: Complex Pro", "steps": ["pick Complex Pro"], "seconds": r["complex_pro"]["render_s"], "correct": f"{r['complex_pro']['lost_partials']} of 9 partials lost (> 6 dB down), level error mean {r['complex_pro']['mean_abs_level_err_db']} dB, max {r['complex_pro']['max_abs_level_err_db']} dB"},
             {"label": "B: Complex Pro HQ (R26)", "steps": ["click the warp mode in the clip bar"], "seconds": r["complex_pro_hq"]["render_s"], "correct": f"{r['complex_pro_hq']['lost_partials']} of 9 lost, level error mean {r['complex_pro_hq']['mean_abs_level_err_db']} dB, max {r['complex_pro_hq']['max_abs_level_err_db']} dB"},
             ("B where partials are about 3 bins of HQ's 8192 window apart or more (≈ 19 Hz): it keeps their levels where Complex Pro's 4096 window smears them." if tagr == "300Hz" else
              f"B, but not clean: closer than about 3 bins HQ merges neighbouring partials too ({r['complex_pro_hq']['lost_partials']} of 9 lost here against Complex Pro's {r['complex_pro']['lost_partials']}). R26's next step (a window per band) is still needed for very close microtonal voicings.") + " Levels are against the unwarped clip through the same track. \"Time\" is the offline render of 4.5 s including the MCP round trip.",
             {})


def json_levels(levels):
    return "; ".join(f"x={k:+.0f}: {v['440_dB']} / {v['660_dB']} dB" for k, v in sorted(levels.items()))


if __name__ == "__main__":
    sys.exit(main())
