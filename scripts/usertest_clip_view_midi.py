#!/usr/bin/env python3
"""MIDI Clip View (Live-style clip boxes + the embedded piano roll): user test and A/B over MCP
-> docs/tests/clip-view-midi/{report.md, results.json, shots/, audio/}.

Clicks through the MIDI Clip View like a user (ui_click / ui_double_click / ui_drag / ui_key on
the nodes of ui_get_tree) in a ReleaseFast 3DAW (scratch HOME, `--no-audio --no-plugin-scan`,
headless engine):

  open a MIDI clip (double-click), the boxes (Clip / Notes / Envelopes; Launch for a session
  clip), the note editor right of them with its loop bar, Fit to Scale, Transpose, Duplicate
  Loop, the expanded Notes box (chance, velocity range), Envelopes (MIDI CC drawn in the lane),
  the loop brace dragged, a box folded, the boxes hidden (the plain piano roll), an audio clip
  still opening the audio Clip View.

A/B: the same three jobs in the old piano-roll-only flow (A: the Boxes chip hides the boxes, the
piano roll is exactly the one before) and in the MIDI Clip View (B):
  1. put a riff with two wrong notes into C major and move it up a scale degree;
  2. ghost hats: the off-beat hats play about half the time, softer and varied (checked in an
     offline render through a one-pad Sampler Rack);
  3. double the loop (its notes copied after it).
Steps, wall time (MCP-driven, the app's time, not a person's) and the result are compared.

Build first: `zig build -Doptimize=ReleaseFast`.

    python3 -I scripts/usertest_clip_view_midi.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, random, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, select_clip  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402

SR = 48000
BPM = 120
SPB = 60 / BPM
BAR = 4 * Q
# C3 E3 F#3 G3 | A3 C#4 E4 G3: F# and C# are out of C major
RIFF = [60, 64, 66, 67, 69, 73, 76, 67]
C_MAJOR = {0, 2, 4, 5, 7, 9, 11}


def degree_up(k):
    """The next key of C major above `k` (k in the scale)."""
    k += 1
    while k % 12 not in C_MAJOR:
        k += 1
    return k


def fit(k):
    """Nearest key of C major (ties go down), as Live 12's Fit to Scale."""
    for d in range(12):
        if (k - d) % 12 in C_MAJOR:
            return k - d
        if (k + d) % 12 in C_MAJOR:
            return k + d
    return k


EXPECT_1 = [degree_up(fit(k)) for k in RIFF]


def hat_wav(path):
    """A short bright click (the ghost-hat test needs a clean attack per hit)."""
    n = int(0.05 * SR)
    rng = random.Random(5)
    prev = 0.0
    x = []
    for i in range(n):
        nz = rng.uniform(-1, 1)
        x.append(0.8 * (nz - prev) * math.exp(-i / (0.008 * SR)))
        prev = nz
    write_wav(path, x)


def centre(n):
    b = n["bounds"]
    return b[0] + b[2] / 2, b[1] + b[3] / 2


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/clip-view-midi")
    a = ap.parse_args()
    findings, notes = [], []
    with Session("clip-view-midi", a.out, a.bin) as S:
        m = S.m
        audio = os.path.join(S.out, "audio")
        os.makedirs(audio, exist_ok=True)
        m.call("project_set_tempo", bpm=BPM)
        for _ in range(80):  # the window opens a moment after the MCP server
            try:
                S.tree()
                break
            except RuntimeError:
                time.sleep(0.25)

        def project():
            return m.call("project_get")

        def track(tid):
            return next(x for x in project()["tracks"] if x["id"] == tid)

        def notes_of(tid, cid):
            t = track(tid)
            return sorted((n for n in t.get("notes", []) if n["clip"] == cid), key=lambda n: (n["tick"], n["key"]))

        def mclip(tid, cid):
            return next(c for c in track(tid)["midi_clips"] if c["id"] == cid)

        def riff_clip(name, start):
            tid = m.call("track_add", name=name, kind="midi")["created"]
            cid = m.call("midi_clip_add", track=tid, start=start, length=2 * BAR, name=name)["created"]
            ids = [m.call("note_add", clip=cid, tick=i * Q, length=Q // 2, key=k, velocity=0.8)["created"] for i, k in enumerate(RIFF)]
            return tid, cid, ids

        def wait_tree(key, tries=40):
            for _ in range(tries):
                T = S.tree()
                if key in T:
                    return T
                time.sleep(0.25)
            return S.tree()

        def hide_boxes(on):
            T = S.tree()
            shown = "clip_view.box.notes" in T
            if shown == on and "clip_view.boxes" in T:
                m.call("ui_click", id="clip_view.boxes")
                S.flush()

        tA, cA, nA = riff_clip("Riff A", 0)
        tB, cB, nB = riff_clip("Riff B", 4 * BAR)
        wait_tree(f"arrangement.track.{tA}.midi_clip.{cA}")
        S.flush()

        # ================================================================ open
        print("== open a MIDI clip")
        m.call("ui_double_click", id=f"arrangement.track.{tB}.midi_clip.{cB}")
        S.flush()
        T = wait_tree("clip_view.box.notes")
        S.check("open", "b.clip_view_shown", "clip_view" in T and T["clip_view"]["value"].get("kind") == "midi", "double-click on the MIDI clip")
        for bx in ("clip", "notes", "envelopes"):
            S.check("open", f"b.box.{bx}", f"clip_view.box.{bx}" in T, "box present")
        S.check("open", "b.no_launch_box", "clip_view.box.launch" not in T, "arrangement clip: no Launch box")
        pr = T.get("piano_roll", {}).get("bounds", [0, 0, 0, 0])
        nb = T.get("clip_view.box.notes", {}).get("bounds", [0, 0, 0, 0])
        S.check("open", "b.editor_right_of_boxes", pr[0] >= nb[0] + nb[2] - 1 and pr[2] >= 380, f"note editor x {pr[0]:.0f} w {pr[2]:.0f}; Notes box ends at {nb[0] + nb[2]:.0f}")
        S.check("open", "b.loop_bar", "clip_view.loop_r" in T and "clip_view.start_m" in T, "loop brace and start marker over the ruler")
        S.check("open", "b.button_notes_kept", any(k.startswith("piano_roll.note.") for k in T), "the D93 note buttons are in the editor")
        S.shot("B-midi-clip-view-open")

        # ================================================================ A/B 1: fit + transpose
        print("== A/B 1: two wrong notes into C major, then up a scale degree")
        select_clip(m, f"arrangement.track.{tA}.midi_clip.{cA}")
        S.flush()
        m.call("ui_double_click", id=f"arrangement.track.{tA}.midi_clip.{cA}")
        S.flush()
        hide_boxes(True)  # A: the piano roll as it was (no boxes)
        T = wait_tree("piano_roll.toolbar")
        S.check("A old flow", "a.plain_piano_roll", "piano_roll.toolbar" in T and "clip_view.box.notes" not in T, "Boxes hides the boxes: the piano roll as before")
        S.shot("A-plain-piano-roll")
        ta = Timer("piano roll only: scale chip, each wrong note by hand, ⌘A, ↑")
        m.call("ui_click", id="piano_roll.scale_mode")
        ta.step("Scale: Major (toolbar)")
        S.flush()
        for i, k in enumerate(RIFF):
            if k % 12 in C_MAJOR:
                continue
            m.call("ui_click", id=f"piano_roll.note.{nA[i]}")
            ta.step(f"click the wrong note {k}")
            m.call("ui_key", key="down")
            ta.step("↓ (a scale step down)")
            S.flush()
        m.call("ui_key", key="a", cmd=True)
        ta.step("⌘A")
        m.call("ui_key", key="up")
        ta.step("↑ (a scale degree up)")
        S.flush()
        ta.stop()
        keys_a = [n["key"] for n in notes_of(tA, cA)]
        S.check("A old flow", "a.result", keys_a == EXPECT_1, f"{keys_a} (want {EXPECT_1})")
        S.shot("A-fit-transpose-done")
        m.call("ui_click", id="piano_roll.scale_mode")  # back to no scale for B (Major → Minor …)
        S.flush()
        # B
        select_clip(m, f"arrangement.track.{tB}.midi_clip.{cB}")
        S.flush()
        hide_boxes(False)
        T = wait_tree("clip_view.box.clip.scale_mode")
        # the scale is shared with A's piano roll (the control bar's key / scale): back to none (not a step)
        for _ in range(12):
            if S.tree().get("piano_roll", {}).get("value", {}).get("scale") == "off":
                break
            m.call("ui_click", id="clip_view.box.clip.scale_mode")
            S.flush()
        tb = Timer("MIDI Clip View: Clip ▸ Scale, Notes ▸ Fit to Scale, Transpose +1")
        m.call("ui_click", id="clip_view.box.clip.scale_mode")
        tb.step("Clip ▸ Scale: Major")
        S.flush()
        m.call("ui_click", id="clip_view.box.notes.fit_scale")
        tb.step("Notes ▸ Fit to Scale")
        S.flush()
        m.call("ui_click", id="clip_view.box.notes.transpose_up")
        tb.step("Notes ▸ Transpose +1 (a scale degree)")
        S.flush()
        tb.stop()
        keys_b = [n["key"] for n in notes_of(tB, cB)]
        S.check("B clip view", "b.fit_transpose_result", keys_b == EXPECT_1, f"{keys_b} (want {EXPECT_1})")
        S.shot("B-fit-transpose-done")
        S.ab("Two wrong notes into C major, then the riff up a scale degree",
             ta.as_dict("all 8 keys right" if keys_a == EXPECT_1 else f"wrong: {keys_a}"),
             tb.as_dict("all 8 keys right" if keys_b == EXPECT_1 else f"wrong: {keys_b}"),
             f"B needs {len(tb.steps)} clicks whatever the number of wrong notes; A needs 2 per wrong note and the user has to spot each one by eye first.",
             {"wrong notes": sum(1 for k in RIFF if k % 12 not in C_MAJOR)})

        # ================================================================ A/B 3: duplicate loop
        print("== A/B 3: double the loop")
        # the old flow's loop-end ± buttons are in the clip bar, which since D122 lives only in the
        # 3DAW Default workspace (one menu click away): A runs there
        m.call("workspace_switch", name="3daw_default")
        S.flush()
        m.call("ui_double_click", id=f"arrangement.track.{tA}.midi_clip.{cA}")  # opens its piano roll there
        S.flush()
        hide_boxes(True)
        n0a = len(notes_of(tA, cA))
        l0a = mclip(tA, cA)["loop"]
        ta3 = Timer("piano roll only: ⌘A, ⌘D, loop end +1 beat ×8")
        m.call("ui_key", key="a", cmd=True)
        ta3.step("⌘A")
        m.call("ui_key", key="d", cmd=True)
        ta3.step("⌘D (duplicate after the selection)")
        S.flush()
        T = S.tree()
        beats = (l0a["end"] - l0a["start"]) // Q
        for i in range(beats):
            if "clip_bar.loop_end_up" not in T:
                break
            m.call("ui_click", id="clip_bar.loop_end_up")
            ta3.step(f"loop end +1 beat ({i + 1})")
        S.flush()
        ta3.stop()
        na, la = notes_of(tA, cA), mclip(tA, cA)["loop"]
        span_a = l0a["end"] - l0a["start"]
        shifts_a = sorted({x["tick"] - y["tick"] for x, y in zip(na[n0a:], na[:n0a])})
        ok_a3 = len(na) == 2 * n0a and la["end"] - la["start"] == 2 * span_a and shifts_a == [span_a]
        S.data["A3_copy_shift_beats"] = [x / Q for x in shifts_a]
        S.check("A old flow", "a.loop_doubled_measured", len(na) == 2 * n0a and la["end"] - la["start"] == 2 * span_a,
                f"{len(na)} notes (was {n0a}); loop {la['start'] // Q}–{la['end'] // Q} beats (was {l0a['start'] // Q}–{l0a['end'] // Q}); copies {[x / Q for x in shifts_a]} beats later (the loop is {span_a / Q})")
        m.call("workspace_switch", name="arrange_session")
        S.flush()
        select_clip(m, f"arrangement.track.{tB}.midi_clip.{cB}")
        S.flush()
        hide_boxes(False)
        n0b = len(notes_of(tB, cB))
        l0b = mclip(tB, cB)["loop"]
        tb3 = Timer("MIDI Clip View: Notes ▸ Dupl. Loop")
        m.call("ui_click", id="clip_view.box.notes.dup_loop")
        tb3.step("Notes ▸ Dupl. Loop")
        S.flush()
        tb3.stop()
        nbb, lb = notes_of(tB, cB), mclip(tB, cB)["loop"]
        ok_b3 = len(nbb) == 2 * n0b and lb["end"] - lb["start"] == 2 * (l0b["end"] - l0b["start"]) and all(x["tick"] - y["tick"] == l0b["end"] - l0b["start"] for x, y in zip(nbb[n0b:], nbb[:n0b]))
        S.check("B clip view", "b.loop_doubled", ok_b3, f"{len(nbb)} notes (was {n0b}); loop {lb['start']}–{lb['end']} (was {l0b['start']}–{l0b['end']})")
        S.shot("B-duplicate-loop")
        m.call("ui_key", key="z", cmd=True)
        S.flush()
        S.check("B clip view", "b.dup_loop_one_undo", len(notes_of(tB, cB)) == n0b and mclip(tB, cB)["loop"]["end"] == l0b["end"], "⌘Z takes the whole Duplicate Loop back")
        m.call("ui_key", key="z", cmd=True, shift=True)
        S.flush()
        S.ab("Double the loop (its notes copied after it)",
             ta3.as_dict("loop and notes doubled" if ok_a3 else f"loop doubled, but the copies land {S.data['A3_copy_shift_beats']} beats later instead of {span_a / Q}: ⌘D copies the selection's span"),
             tb3.as_dict("loop and notes doubled, one undo step" if ok_b3 else "not the same result"),
             f"B is one click; A takes {len(ta3.steps)} (the loop end moves a beat per click, and ⌘D copies the selection's span, which only matches the loop when the last note ends on it).",
             {"loop beats before": (l0a["end"] - l0a["start"]) // Q})

        # ================================================================ A/B 2: ghost hats
        print("== A/B 2: ghost hats (chance + velocity range)")
        kit = os.path.join(S.scratch, "kit")
        os.makedirs(kit)
        hat_wav(os.path.join(kit, "01 hat.wav"))
        tH = m.call("track_add", name="Hats", kind="midi")["created"]
        r = m.call("rack_load", track=tH, paths=[kit])
        pads = m.call("rack_state", device=r["device"])["pads"]
        pad = pads[0]["note"]
        cH = m.call("midi_clip_add", track=tH, start=8 * BAR, length=BAR, name="Hats")["created"]
        hats = [m.call("note_add", clip=cH, tick=i * Q // 2, length=Q // 4, key=pad, velocity=100 / 127)["created"] for i in range(8)]
        S.flush()
        hide_boxes(False)
        T = wait_tree("clip_view.box.notes")
        tb2 = Timer("MIDI Clip View: select the off-beats, », Chance, Vel. range")
        m.call("ui_double_click", id=f"arrangement.track.{tH}.midi_clip.{cH}")
        tb2.step("double-click the clip")
        S.flush()
        for i in range(1, 8, 2):
            nid = f"piano_roll.note.{hats[i]}"
            if i > 1:  # ui_click carries no modifiers: a zero-length drag with ⇧ is a ⇧-click
                m.call("ui_drag", **{"from": nid, "to": nid, "steps": 1, "modifiers": {"shift": True}})
            else:
                m.call("ui_click", id=nid)
            tb2.step(f"{'⇧' if i > 1 else ''}click off-beat {(i + 1) // 2}")
        S.flush()
        m.call("ui_click", id="clip_view.box.notes.expand")
        tb2.step("Notes ▸ » (expanded view)")
        S.flush()
        T = wait_tree("clip_view.box.notes.chance")
        x, y = centre(T["clip_view.box.notes.chance"])
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y + 63.5}, "steps": 6})
        tb2.step("drag Chance to 50 %")
        S.flush()
        T = S.tree()
        x, y = centre(T["clip_view.box.notes.vel_range"])
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y + 40}, "steps": 6})
        tb2.step("drag Vel. range to −40")
        S.flush()
        tb2.stop()
        hn = {n["id"]: n for n in notes_of(tH, cH)}
        ch = [round(hn[h]["chance"], 2) for h in hats]
        vr = [round(hn[h]["vel_range"] * 127) for h in hats]
        S.check("B clip view", "b.chance_set", ch[1::2] == [0.5] * 4 and ch[0::2] == [1.0] * 4, f"chance per hat {ch}")
        S.check("B clip view", "b.vel_range_set", vr[1::2] == [-40] * 4 and vr[0::2] == [0] * 4, f"velocity range per hat {vr}")
        S.shot("B-ghost-hats-expanded")
        # render 32 bars of the looped clip (the clip is stretched over them; it loops)
        m.call("midi_clip_trim", clip=cH, start=8 * BAR, length=32 * BAR, offset=0)
        S.flush()
        for t in (tA, tB):
            m.call("track_set_mute", track=t, on=True)
        p = os.path.join(audio, "B-ghost-hats-32-bars.wav")
        m.call("render_offline", start=8 * BAR, end=40 * BAR, path=p)
        _, chs = read_wav(p)
        xs = chs[0]
        write_wav(p, xs)
        peaks = []
        for i in range(32 * 8):
            t0 = int(i * SPB / 2 * SR)
            seg = xs[t0:t0 + int(0.02 * SR)]
            peaks.append(max((abs(v) for v in seg), default=0))
        on = [pk for i, pk in enumerate(peaks) if i % 2 == 0]
        off = [pk for i, pk in enumerate(peaks) if i % 2 == 1]
        ref = max(on) if on else 1
        played = [pk for pk in off if pk > 0.1 * ref]
        S.data["ghost_hats"] = {"on_beat_peaks": [round(v, 3) for v in on[:16]], "off_beat_peaks": [round(v, 3) for v in off[:32]]}
        S.check("B render", "b.on_beats_all_play", sum(1 for pk in on if pk > 0.5 * ref) == len(on), f"{sum(1 for pk in on if pk > 0.5 * ref)}/{len(on)} on-beat hats")
        S.check("B render", "b.off_beats_about_half", 0.3 * len(off) <= len(played) <= 0.7 * len(off), f"{len(played)}/{len(off)} off-beat hats played ({100 * len(played) / max(1, len(off)):.0f} %)")
        spread_off = (max(played) - min(played)) / ref if played else 0
        spread_on = (max(on) - min(on)) / ref if on else 0
        S.check("B render", "b.off_beats_softer_varied", played and max(played) <= ref * 1.01 and spread_off > 0.1 and spread_on < 0.02, f"off-beat peaks {min(played) / ref:.2f}–{max(played) / ref:.2f} of the on-beats (spread {spread_off:.2f}; on-beats spread {spread_on:.3f})")
        S.ab("Ghost hats: the off-beats play about half the time, softer and varied",
             {"label": "piano roll only", "steps": [], "seconds": None, "correct": "not possible: no per-note chance or velocity range (only fixed velocities, or a humanise that is the same every pass)"},
             tb2.as_dict(f"{len(played)}/{len(off)} off-beats played over 32 bars, peaks {min(played) / ref:.2f}–{max(played) / ref:.2f} of the on-beats" if played else "no off-beats played"),
             "Only B can do it: Chance and Velocity Range are new per-note values, rolled per note and pass in the engine (the same in every render).", {"render": "32 bars at 120 BPM through a one-pad Sampler Rack"})
        m.call("ui_click", id="clip_view.box.notes.expand")
        S.flush()
        # A: the old flow has no per-note chance or velocity range
        hide_boxes(True)
        T = S.tree()
        has_a = any(("chance" in k or "vel_range" in k) for k in T if k.startswith("piano_roll"))
        S.check("A old flow", "a.no_chance_control", "piano_roll.toolbar" in T and not has_a, "the piano roll alone has no Chance / Velocity Range")
        hide_boxes(False)

        # ================================================================ more of B
        print("== B: envelopes, loop bar, boxes")
        select_clip(m, f"arrangement.track.{tB}.midi_clip.{cB}")
        S.flush()
        m.call("ui_click", id="clip_view.box.envelopes.device")  # Note Expression → MIDI Ctrl
        S.flush()
        T = S.tree()
        S.check("B envelopes", "b.env_midi_ctrl", T.get("piano_roll", {}).get("value", {}).get("lane") == "cc", f"lane {T.get('piano_roll', {}).get('value', {}).get('lane')}, CC {T.get('piano_roll', {}).get('value', {}).get('cc')}")
        lane = T["piano_roll.velocity"]["bounds"]
        grown = None
        if lane[3] < 40 and "area.divider.bottom" in T:  # the Live layout's bottom area is short: drag it taller to see the lane
            dv = T["area.divider.bottom"]["bounds"]
            grown = (dv[0] + dv[2] / 2, dv[1] + dv[3] / 2)
            m.call("ui_drag", **{"from": {"x": grown[0], "y": grown[1]}, "to": {"x": grown[0], "y": grown[1] - 260}, "steps": 8})
            S.flush()
            T = S.tree()
            lane = T["piano_roll.velocity"]["bounds"]
        for fx, fy in ((0.15, 0.7), (0.45, 0.3), (0.75, 0.5)):
            m.call("ui_click", x=lane[0] + lane[2] * fx, y=lane[1] + lane[3] * fy)
            S.flush()
        S.flush(2)
        pts = [k for k in S.tree() if k.startswith("piano_roll.cc.")]
        S.check("B envelopes", "b.cc_points_drawn", len(pts) == 3, f"{len(pts)} CC 1 points in the clip's window")
        S.shot("B-envelope-cc1")
        if grown:  # and back, so the arrangement keeps its rows on screen
            m.call("ui_drag", **{"from": {"x": grown[0], "y": grown[1] - 260}, "to": {"x": grown[0], "y": grown[1]}, "steps": 8})
            S.flush()
        m.call("ui_click", id="clip_view.box.envelopes.device")  # → Mixer
        S.flush()
        T = S.tree()
        S.check("B envelopes", "b.env_mixer", T.get("clip_view.box.envelopes.control", {}).get("name") == "Envelope control" and T["piano_roll"]["value"]["lane"] == "param", "Mixer ▸ Volume")
        for _ in range(2):  # → device (Sampler Rack has none here: back to Note Expression)
            m.call("ui_click", id="clip_view.box.envelopes.device")
        S.flush()
        # the loop brace: its end one bar later
        l0 = mclip(tB, cB)["loop"]
        T = S.tree()
        ppq = T["piano_roll"]["value"]["ppq"]
        x, y = centre(T["clip_view.loop_r"])
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x + 4 * ppq, "y": y}, "steps": 6})
        S.flush()
        l1 = mclip(tB, cB)["loop"]
        S.check("B loop bar", "b.loop_end_dragged", l1["end"] == l0["end"] + BAR, f"loop end {l0['end'] // Q} → {l1['end'] // Q} beats")
        S.shot("B-loop-brace-dragged")
        m.call("ui_key", key="z", cmd=True)
        S.flush()
        # fold a box: the editor grows
        T = S.tree()
        w0 = T["piano_roll"]["bounds"][2]
        m.call("ui_click", id="clip_view.box.notes.header")
        S.flush()
        T = S.tree()
        S.check("B boxes", "b.fold_notes", T["piano_roll"]["bounds"][2] > w0 + 120, f"note editor width {w0:.0f} → {T['piano_roll']['bounds'][2]:.0f} pt")
        S.shot("B-notes-box-folded")
        m.call("ui_click", id="clip_view.box.notes.header")
        S.flush()
        # an audio clip still opens the audio Clip View
        src = os.path.join(S.scratch, "tone.wav")
        write_wav(src, [0.3 * math.sin(2 * math.pi * 220 * i / SR) for i in range(SR)])
        med = m.call("media_import", path=src)["media"]
        tAu = m.call("track_add", name="Audio")["created"]
        cAu = m.call("clip_add", track=tAu, media=med, start=12 * BAR, length=4 * Q, name="Tone")["created"]
        S.flush()
        T = wait_tree(f"arrangement.track.{tAu}.clip.{cAu}")
        m.call("ui_hover", id=f"arrangement.track.{tAu}.clip.{cAu}")  # scrolls it into view (bar 13 is off screen)
        bb = S.tree()[f"arrangement.track.{tAu}.clip.{cAu}"]["bounds"]
        m.call("ui_double_click", x=bb[0] + 12, y=bb[1] + 6)
        S.flush()
        T = wait_tree("clip_view.box.sample")
        S.check("audio", "audio.clip_view_unchanged", "clip_view.box.sample" in T and "clip_view.editor" in T and "clip_view.box.notes" not in T, "an audio clip opens the audio Clip View (Sample box, sample editor)")
        S.shot("audio-clip-view-unchanged")
        m.call("ui_double_click", id=f"arrangement.track.{tB}.midi_clip.{cB}")
        S.flush()
        T = wait_tree("clip_view.box.notes")
        S.check("B open", "b.back_to_midi", "clip_view.box.notes" in T, "double-clicking the MIDI clip again shows its boxes")
        S.shot("B-final")

        S.data["A1"] = {"steps": ta.steps, "seconds": ta.seconds}
        S.data["B1"] = {"steps": tb.steps, "seconds": tb.seconds}
    findings.append("Fit to Scale and Transpose act on the selection, else the whole clip, as one undo step each; with a scale set, Transpose walks scale degrees (an octave stays an octave), so the riff stays in key.")
    findings.append("Chance and Velocity Range are rolled per note and per pass from the note id and the pass's song position, so a render is repeatable (an offline render and playback agree); Live rolls them live, so two Live playbacks differ.")
    findings.append("Envelopes edit the track's automation inside the clip's window (MIDI CC, mixer, device parameters) and the per-note MPE curves (pitch bend, pressure, slide); 3DAW has no clip-owned envelopes that move with the clip or loop independently, as Live's do.")
    notes += [
        "A is the plain piano roll exactly as before the MIDI Clip View (the Boxes chip in the title row hides the boxes); B is the MIDI Clip View. Both act on identical clips.",
        "Times are MCP-driven wall time of the app, not a person's; the step count is the user-facing measure. A's steps do not count the time to spot the wrong notes by eye.",
        "Audio in `audio/` is 16-bit mono, 48 kHz: 32 bars of the ghost-hat clip rendered offline.",
        "The Launch box (session clips) is checked in the unit tests (`src/ui/clip_view_midi_test.zig`), not here: the arrangement has no session slot to double-click.",
    ]
    return S.write_report(
        "MIDI Clip View",
        "Live's MIDI Clip View in the detail area: Clip / Notes / Envelopes / Launch boxes on the audio Clip View's and the device panels' layout (same header, rows, hairlines; each folds), "
        "and the piano roll embedded on the right as the note editor (D93's button-like notes, fold and scale highlighting) with a loop bar holding the start / end markers and the loop brace. "
        "Three jobs are done in the old piano-roll-only flow (A) and in the MIDI Clip View (B). Clean-room from Live's manual; nothing was decompiled.",
        findings, notes)


if __name__ == "__main__":
    sys.exit(main())
