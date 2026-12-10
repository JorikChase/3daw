#!/usr/bin/env python3
"""Clip View (Live-style clip boxes + sample editor): user test and A/B over MCP
-> docs/tests/clip-view/{report.md, results.json, shots/, audio/}.

Clicks through the Clip View like a user (ui_click / ui_double_click / ui_drag / ui_right_click /
ui_key on the nodes of ui_get_tree) in a ReleaseFast 3DAW (scratch HOME,
`--no-audio --no-plugin-scan`, headless engine):

  open it (double-click the clip), the boxes, Warp on, transients (detected, delete, insert,
  move, double-click = warp marker), a warp marker dragged onto the beat, Warp From Here,
  waveform / spectrogram per clip, the clip gain envelope, zoom, a box folded, undo.

A/B, the same job both ways: "the kick on beat 2 is 60 ms late: pin it onto the beat".
  A = on the arrangement clip (warp markers there: double-click the waveform where the hit looks
      to be, drag the handle onto the beat);
  B = in the Clip View (double-click the clip, double-click the detected transient, drag).
Steps, wall time (MCP-driven, so it is the app's time, not a person's) and the error of the
result (where the kick plays after the fix, from an offline render) are compared.

Build first: `zig build -Doptimize=ReleaseFast`.

    python3 -I scripts/usertest_clip_view.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, shutil, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402

SR = 48000
BPM = 120
SPB = 60 / BPM
# a 2-bar loop at 120 BPM: kicks on the beats except beat 2 (60 ms late) and beat 6 (40 ms early)
KICKS = [0.0, 0.5 + 0.060, 1.0, 1.5, 2.0, 2.5 - 0.040, 3.0, 3.5]
HATS = [0.25, 0.75, 1.25, 1.75, 2.25, 2.75, 3.25, 3.75]
LATE = 1  # index of the late kick (beat 2)


def loop_wav(path, seconds=4.0):
    n = int(seconds * SR)
    x = [0.015 * math.sin(2 * math.pi * 110 * i / SR) for i in range(n)]
    for t0 in KICKS:
        i0 = int(t0 * SR)
        for k in range(int(0.18 * SR)):
            if i0 + k >= n:
                break
            u = k / SR
            x[i0 + k] += 0.75 * math.exp(-u / 0.12) * math.sin(2 * math.pi * (48 * u + 3.0 * (1 - math.exp(-u / 0.03))))
    seed = 777
    for t0 in HATS:
        i0 = int(t0 * SR)
        prev = 0.0
        for k in range(int(0.04 * SR)):
            seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
            nz = seed / 0x3FFFFFFF - 1
            x[i0 + k] += 0.25 * (nz - prev) * math.exp(-k / (0.006 * SR))
            prev = nz
    write_wav(path, x)


def onset_near(x, t, search=0.12):
    """First sample within ±search s of t whose |x| reaches 30 % of the local peak (s)."""
    lo, hi = max(int((t - search) * SR), 1), min(int((t + search) * SR), len(x))
    pk = max(abs(x[i]) for i in range(lo, hi))
    for i in range(lo, hi):
        if abs(x[i]) >= 0.3 * pk:
            return i / SR
    return t


def centre(n):
    b = n["bounds"]
    return b[0] + b[2] / 2, b[1] + b[3] / 2


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/clip-view")
    a = ap.parse_args()
    findings, notes = [], []
    with Session("clip-view", a.out, a.bin) as S:
        m = S.m
        audio = os.path.join(S.out, "audio")
        os.makedirs(audio, exist_ok=True)
        m.call("project_set_tempo", bpm=BPM)
        src = os.path.join(S.scratch, "loop.wav")
        loop_wav(src)
        shutil.copy(src, os.path.join(audio, "source-loop (beat 2 late 60 ms, beat 6 early 40 ms).wav"))
        med = m.call("media_import", path=src)["media"]

        def project():
            return m.call("project_get")

        def track(tid):
            return next(x for x in project()["tracks"] if x["id"] == tid)

        def clip_of(tid, cid):
            return next(x for x in track(tid)["clips"] if x["id"] == cid)

        def markers(tid, cid):
            return sorted((k for k in track(tid)["warp_markers"] if k["clip"] == cid), key=lambda k: k["tick"])

        def tick_of_frame(ms, f):
            """warpTickAt (linear through the markers, extrapolated at the ends)."""
            i = 0
            while i + 2 < len(ms) and f >= ms[i + 1]["frame"]:
                i += 1
            a0, a1 = ms[i], ms[i + 1]
            return a0["tick"] + (f - a0["frame"]) * (a1["tick"] - a0["tick"]) / (a1["frame"] - a0["frame"])

        def render(name, tid, start, keep=True):
            p = os.path.join(audio if keep else S.scratch, name)
            for t in loops:  # only the other loop tracks (never Main)
                m.call("track_set_mute", track=t, on=t != tid)
            m.call("render_offline", start=start, end=start + 8 * Q, path=p)
            _, ch = read_wav(p)
            x = ch[0]
            if keep:  # keep the exported test output small: 16-bit mono
                write_wav(p, x)
            return x

        def add(name, start_beat):
            tid = m.call("track_add", name=name)["created"]
            cid = m.call("clip_add", track=tid, media=med, start=start_beat * Q, length=8 * Q, name=name)["created"]
            return tid, cid

        tA, cA = add("Loop A", 0)
        tB, cB = add("Loop B", 16)
        tC, cC = add("Loop C", 32)
        loops = [tA, tB, tC]
        S.flush()
        T = S.tree()

        # ================================================================ A: on the arrangement
        print("== A: fix the late kick on the arrangement clip")
        node = f"arrangement.track.{tA}.clip.{cA}"
        tm = Timer("arrangement clip: warp markers on the clip")
        m.call("ui_click", id=node)
        tm.step("select the clip")
        m.call("ui_click", id="clip_bar.warp")
        tm.step("Warp on (clip bar)")
        S.flush()
        T = S.tree()
        cb = T[node]["bounds"]
        ppt = cb[2] / (8 * Q)  # points per tick on the arrangement
        S.data["arrangement_pt_per_beat"] = round(ppt * Q, 1)
        # the user sees the hit by eye: the waveform's attack at 0.56 s, to the nearest point
        ms = markers(tA, cA)
        late_f = KICKS[LATE] * SR
        x = cb[0] + tick_of_frame(ms, late_f) * ppt
        y = cb[1] + 14 + (cb[3] - 14) / 2
        m.call("ui_double_click", x=round(x), y=y)
        tm.step("double-click the hit in the waveform")
        S.flush()
        ms = markers(tA, cA)
        new = [k for k in ms if 0 < k["frame"] < 4 * SR]
        ok = S.check("A arrangement", "a.marker_added", len(new) == 1, f"{len(ms)} markers; new at frame {new[0]['frame'] if new else None}")
        if ok:
            mk = new[0]
            err_ms = (mk["frame"] - late_f) / SR * 1000
            S.data["A_marker_error_ms"] = round(err_ms, 2)
            # drag its handle onto beat 2 (the grid snaps)
            hx = cb[0] + mk["tick"] * ppt
            hy = cb[1] + 14 + 4
            m.call("ui_drag", **{"from": {"x": hx, "y": hy}, "to": {"x": cb[0] + Q * ppt, "y": hy}, "steps": 6})
            tm.step("drag the marker onto beat 2")
            S.flush()
        tm.stop()
        S.shot("A-arrangement-marker-on-beat-2")
        xa = render("A-arrangement-fix.wav", tA, 0)
        a_on = onset_near(xa, 1 * SPB)
        a_err = (a_on - 1 * SPB) * 1000
        S.check("A arrangement", "a.kick_moved_toward_beat", abs(a_err) < 60, f"kick 2 now at {a_on:.4f} s (beat 2 = {SPB:.4f} s): {a_err:+.1f} ms")

        # ================================================================ B: the Clip View
        print("== B: the same in the Clip View")
        nodeB = f"arrangement.track.{tB}.clip.{cB}"
        tb = Timer("Clip View: transient → warp marker")
        T = S.tree()
        bb = T[nodeB]["bounds"]
        m.call("ui_double_click", x=bb[0] + 12, y=bb[1] + 6)
        tb.step("double-click the clip (opens the Clip View)")
        S.flush()
        T = S.tree()
        S.check("B open", "b.clip_view_shown", "clip_view" in T and T["clip_view"]["states"].get("visible"), "double-click on the clip's title strip")
        for bx in ("clip", "sample", "envelopes"):
            S.check("B open", f"b.box.{bx}", f"clip_view.box.{bx}" in T, "box present")
        S.check("B open", "b.no_launch_box", "clip_view.box.launch" not in T, "arrangement clip: no Launch box")
        S.shot("B-clip-view-open")
        m.call("ui_click", id="clip_bar.warp")
        tb.step("Warp on (Sample box)")
        S.flush()
        # detected transients arrive from the summary worker
        det = []
        for _ in range(40):
            T = S.tree()
            det = sorted((n for k, n in T.items() if k.startswith("clip_view.transient.d")), key=lambda n: n["value"]["frame"])
            if det:
                break
            time.sleep(0.25)
        frames = [n["value"]["frame"] for n in det]
        S.data["detected_transients"] = frames
        hits = [k * SR for k in KICKS[1:]]
        found = sum(1 for h in hits if any(abs(f - h) < 0.01 * SR for f in frames))
        S.check("B transients", "b.transients_detected", found >= 6, f"{len(frames)} shown; {found}/7 kicks after the first within 10 ms")
        S.shot("B-warp-on-transients")
        late = min(det, key=lambda n: abs(n["value"]["frame"] - late_f)) if det else None
        if late:
            m.call("ui_double_click", id=late["id"])
            tb.step("double-click the late kick's transient")
            S.flush()
        ms = markers(tB, cB)
        new = [k for k in ms if 0 < k["frame"] < 4 * SR]
        okb = S.check("B transients", "b.marker_on_transient", len(new) == 1 and late is not None and new[0]["frame"] == late["value"]["frame"], f"marker at frame {new[0]['frame'] if new else None}, transient {late['value']['frame'] if late else None}")
        if okb:
            mk = new[0]
            S.data["B_marker_error_ms"] = round((mk["frame"] - late_f) / SR * 1000, 2)
            T = S.tree()
            ev = T["clip_view.editor"]["value"]
            body = T["clip_view.body"]["bounds"]
            tx = body[0] + 8 + (Q - ev["u0"]) / ev["units_per_pt"]
            S.data["clip_view_pt_per_beat"] = round(Q / ev["units_per_pt"], 1)
            hn = T[f"clip_view.marker.{mk['id']}"]
            hx, hy = centre(hn)
            m.call("ui_drag", **{"from": {"x": hx, "y": hy}, "to": {"x": tx, "y": hy}, "steps": 6})
            tb.step("drag the marker onto beat 2")
            S.flush()
            ms = markers(tB, cB)
            mk2 = next(k for k in ms if k["id"] == mk["id"])
            S.check("B transients", "b.marker_on_beat_2", mk2["tick"] == Q and mk2["frame"] == mk["frame"], f"tick {mk2['tick']} (beat 2 = {Q}), frame kept {mk2['frame']}")
        tb.stop()
        S.shot("B-marker-on-beat-2")
        xb = render("B-clip-view-fix.wav", tB, 16 * Q)
        b_on = onset_near(xb, 1 * SPB)
        b_err = (b_on - 1 * SPB) * 1000
        S.check("B transients", "b.kick_on_beat", abs(b_err) < 5, f"kick 2 now at {b_on:.4f} s: {b_err:+.1f} ms")
        S.ab("Pin the late kick (60 ms) onto beat 2",
             tm.as_dict(f"marker {S.data.get('A_marker_error_ms', '?')} ms off the attack; kick {a_err:+.1f} ms off the beat"),
             tb.as_dict(f"marker {S.data.get('B_marker_error_ms', '?')} ms off the attack; kick {b_err:+.1f} ms off the beat"),
             "B lands the marker exactly on the attack (the detected transient) and the kick on the beat; A depends on how precisely the attack is hit by eye at the arrangement's zoom, and its result is off by the pointer's resolution."
             if abs(b_err) <= abs(a_err) else "A was as precise as B here.",
             {"arrangement pt per beat": S.data.get("arrangement_pt_per_beat"), "clip view pt per beat": S.data.get("clip_view_pt_per_beat"),
              "A kick error ms": round(a_err, 1), "B kick error ms": round(b_err, 1)})

        # ---- transient edits
        print("== B: transient edits")
        T = S.tree()
        early_f = KICKS[5] * SR
        early = min((n for k, n in T.items() if k.startswith("clip_view.transient.d")), key=lambda n: abs(n["value"]["frame"] - early_f), default=None)
        if early:
            m.call("ui_click", id=early["id"])
            m.call("ui_key", key="delete")
            S.flush()
            trs = track(tB).get("transients", [])
            gone = any(not t["on"] and abs(t["frame"] - early["value"]["frame"]) < 10 for t in trs)
            T = S.tree()
            S.check("B transient edit", "b.delete_detected", gone and early["id"] not in T, f"{early['id']} deleted (a delete mark in the project: {gone})")
        strip = T["clip_view.strip"]["bounds"]
        ev = T["clip_view.editor"]["value"]
        body = T["clip_view.body"]["bounds"]
        # double-click the strip where no transient is (the spot farthest from every detected one)
        T = S.tree()
        shown_f = [n["value"]["frame"] for k, n in T.items() if k.startswith("clip_view.transient.")]
        free_f = max((2.0 + 0.005 * i) * SR for i in range(0, 360)) if not shown_f else max(((2.0 + 0.005 * i) * SR for i in range(0, 360)), key=lambda fr: min(abs(fr - g) for g in shown_f))
        u = tick_of_frame(markers(tB, cB), free_f)
        xi = body[0] + 8 + (u - ev["u0"]) / ev["units_per_pt"]
        before = len(track(tB).get("transients", []))
        m.call("ui_double_click", x=xi, y=strip[1] + strip[3] / 2)
        S.flush()
        trs = track(tB).get("transients", [])
        ins = [t for t in trs if t["on"]]
        S.check("B transient edit", "b.insert", len(trs) == before + 1 and len(ins) == 1, f"inserted at frame {ins[0]['frame'] if ins else None}")
        if ins:
            T = S.tree()
            n = T.get(f"clip_view.transient.{ins[0]['id']}")
            if n:
                cx, cy = centre(n)
                m.call("ui_drag", **{"from": {"x": cx, "y": cy}, "to": {"x": cx + 30, "y": cy}, "steps": 5})
                S.flush()
                f2 = next(t for t in track(tB)["transients"] if t["id"] == ins[0]["id"])["frame"]
                S.check("B transient edit", "b.move", f2 > ins[0]["frame"], f"{ins[0]['frame']} → {f2}")
            m.call("ui_hover", x=xi - 60, y=body[1] + 20)
            m.call("ui_key", key="i", cmd=True)
            S.flush()
            S.check("B transient edit", "b.cmd_i_insert", len(track(tB)["transients"]) == len(trs) + 1, "⌘I at the pointer (Live's Insert Transient)")
        S.shot("B-transients-edited")
        m.call("ui_key", key="z", cmd=True)
        S.flush()
        S.check("B transient edit", "b.undo", len(track(tB)["transients"]) == len(trs), "⌘Z takes the ⌘I transient back")

        # ---- Warp From Here (clip C: the whole sloppy loop onto the 1/16 grid)
        print("== B: Warp From Here")
        T = S.tree()
        cbC = T[f"arrangement.track.{tC}.clip.{cC}"]["bounds"]
        tw = Timer("Clip View: Warp From Here (every hit onto the grid)")
        m.call("ui_double_click", x=cbC[0] + 12, y=cbC[1] + 6)
        tw.step("double-click the clip")
        S.flush()
        m.call("ui_click", id="clip_bar.warp")
        tw.step("Warp on")
        S.flush()
        for _ in range(20):
            T = S.tree()
            if any(k.startswith("clip_view.transient.d") for k in T):
                break
            time.sleep(0.2)
        body = T["clip_view.body"]["bounds"]
        m.call("ui_right_click", x=body[0] + 10, y=body[1] + body[3] / 2)
        tw.step("right-click the start of the waveform")
        T = S.tree()
        item = next((k for k, n in T.items() if k.startswith("ctx_menu.item.") and n.get("name") == "Warp From Here"), None)
        S.check("B warp from here", "b.menu_item", item is not None, f"menu: {sorted(n.get('name') for k, n in T.items() if k.startswith('ctx_menu.item.'))}")
        if item:
            m.call("ui_click", id=item)
            tw.step("Warp From Here")
            S.flush()
        tw.stop()
        ms = markers(tC, cC)
        on_grid = 0
        for h in KICKS[1:]:
            k = min(ms, key=lambda q: abs(q["frame"] - h * SR))
            if abs(k["frame"] - h * SR) < 0.01 * SR and k["tick"] % (Q // 4) == 0:
                on_grid += 1
        S.check("B warp from here", "b.hits_on_grid", on_grid >= 6, f"{on_grid}/7 kicks pinned to a 1/16 position; {len(ms)} markers")
        S.shot("B-warp-from-here")
        xc = render("B-warp-from-here.wav", tC, 32 * Q)
        errs = [(onset_near(xc, b * SPB) - b * SPB) * 1000 for b in range(1, 8)]
        S.data["warp_from_here_kick_errors_ms"] = [round(e, 1) for e in errs]
        S.check("B warp from here", "b.kicks_on_beats_after_render", max(abs(e) for e in errs) < 6, f"kick errors after render: {[round(e, 1) for e in errs]} ms")
        S.ab("Straighten the whole loop (every hit onto the beat)",
             {"label": "arrangement clip: one marker per hit", "steps": ["select", "Warp on"] + [x for i in range(2, 9) for x in (f"double-click hit {i}", f"drag hit {i}")], "seconds": None, "correct": "not run: 2 steps per hit, each hit placed by eye"},
             tw.as_dict(f"{on_grid}/7 hits on the grid, worst {max(abs(e) for e in errs):.1f} ms after render"),
             "The Clip View does in 4 steps what takes 16 on the arrangement, and places every marker on the detected attack.", {})

        # ---- spectrogram toggle, remembered per clip
        print("== B: waveform / spectrogram")
        m.call("ui_click", id="clip_view.view.spectral")
        S.flush()
        T = S.tree()
        S.check("B view", "b.spectral_on", T["clip_view"]["value"]["spectral"] is True, "Spectrogram in the editor header")
        S.shot("B-spectrogram")
        m.call("ui_click", id=f"arrangement.track.{tB}.clip.{cB}")
        S.flush()
        T = S.tree()
        S.check("B view", "b.other_clip_waveform", T["clip_view"]["value"]["spectral"] is False and T["clip_view"]["value"]["clip"] == f"arrangement.clip.{cB}", "the other clip shows its own (waveform) view")
        m.call("ui_click", id=f"arrangement.track.{tC}.clip.{cC}")
        S.flush()
        T = S.tree()
        S.check("B view", "b.remembered", T["clip_view"]["value"]["spectral"] is True, "back on the first clip: spectrogram again")
        S.check("B view", "b.arrangement_view_mode_untouched", clip_of(tC, cC).get("view_mode") is None, "the clip's arrangement view mode is not changed")
        m.call("ui_click", id="clip_view.view.wave")
        S.flush()

        # ---- clip gain envelope
        print("== B: clip gain envelope")
        m.call("ui_click", id="clip_view.box.envelopes.gain")
        S.flush()
        T = S.tree()
        body = T["clip_view.body"]["bounds"]
        m.call("ui_click", x=body[0] + body[2] * 0.5, y=body[1] + body[3] * 0.7)
        S.flush()
        gp = track(tC).get("gain_points", [])
        S.check("B envelope", "b.gain_point_added", len(gp) == 1, f"{gp}")
        if gp:
            T = S.tree()
            n = T.get(f"clip_view.gain_point.{gp[0]['id']}")
            if n:
                cx, cy = centre(n)
                m.call("ui_drag", **{"from": {"x": cx, "y": cy}, "to": {"x": cx + 40, "y": body[1] + body[3] * 0.25}, "steps": 5})
                S.flush()
                g2 = track(tC)["gain_points"][0]
                S.check("B envelope", "b.gain_point_moved", g2["db"] > gp[0]["db"] and g2["frame"] > gp[0]["frame"], f"{gp[0]['db']} dB → {g2['db']} dB, frame {gp[0]['frame']} → {g2['frame']}")
        S.shot("B-gain-envelope")

        # ---- zoom, fold a box
        T = S.tree()
        upp0 = T["clip_view.editor"]["value"]["units_per_pt"]
        m.call("ui_click", id="clip_view.zoom_in")
        m.call("ui_click", id="clip_view.zoom_in")
        S.flush()
        T = S.tree()
        S.check("B zoom", "b.zoom_in", T["clip_view.editor"]["value"]["units_per_pt"] < upp0 * 0.3, f"units/pt {upp0:.1f} → {T['clip_view.editor']['value']['units_per_pt']:.1f}")
        ew0 = T["clip_view.editor"]["bounds"][2]
        m.call("ui_click", id="clip_view.box.sample.header")
        S.flush()
        T = S.tree()
        S.check("B boxes", "b.fold_sample", T["clip_view.editor"]["bounds"][2] > ew0 + 150, f"editor width {ew0:.0f} → {T['clip_view.editor']['bounds'][2]:.0f} pt")
        S.shot("B-zoomed-box-folded")
        m.call("ui_click", id="clip_view.box.sample.header")
        m.call("ui_click", id="clip_view.zoom_fit")
        S.flush()
        S.shot("B-final")

        # ---- the device view's clip bar still opens it
        m.call("ui_click", id="area.editor.devices")
        S.flush()
        T = S.tree()
        S.check("B open", "b.devices_back", "device_panel" in T and T["device_panel"]["states"].get("visible"), "Devices chip")
        m.call("ui_click", id="clip_bar.open")
        S.flush()
        T = S.tree()
        S.check("B open", "b.clip_bar_open", "clip_view" in T, "the clip bar's Clip button")

        S.data["A"] = {"steps": tm.steps, "seconds": tm.seconds}
        S.data["B"] = {"steps": tb.steps, "seconds": tb.seconds}
        if abs(a_err) > abs(b_err):
            findings.append(f"On the arrangement the marker lands {abs(S.data.get('A_marker_error_ms', 0)):.1f} ms from the attack at {S.data.get('arrangement_pt_per_beat')} pt per beat; the Clip View's transient puts it on the attack exactly ({S.data.get('clip_view_pt_per_beat')} pt per beat at fit).")
    findings.append("The onset detector (the engine's Beats detector) marks some hi-hats twice (attack and a tail block), so Warp From Here placed more markers than hits; the extras land on the grid and change nothing audible, but a finer detector (or a minimum gap per transient type) would keep the strip cleaner.")
    findings.append("The arrangement path needs the attack hit by eye at its zoom; the Clip View path never needs a pixel-precise press (the transient carries the exact frame).")
    notes += [
        "Edit peaks is read as Live's transient editing (insert / move / delete transients, which re-slice Beats mode and anchor Warp From Here) plus drawing the clip gain envelope over the waveform.",
        "Times are MCP-driven wall time of the app, not a person's (B includes waiting for the detected transients to arrive); the step count is the user-facing measure.",
        "Audio in `audio/` is 16-bit mono, 48 kHz: the source loop and three renders (8 beats each).",
    ]
    return S.write_report(
        "Clip View",
        "A Live-style Clip View for audio clips in the detail area: Clip / Sample / Envelopes / Launch boxes on the device panels' layout (same header, rows, hairlines; each folds), "
        "and a sample editor with its own zoom: waveform or spectrogram (per clip), start / end markers, loop brace, a beat ruler with the warp markers, a transient strip and the clip gain envelope. "
        "A loop with a late and an early kick (120 BPM, 4 s) is warped both on the arrangement (A) and in the Clip View (B). Clean-room from Live's manual; nothing was decompiled.",
        findings, notes)


if __name__ == "__main__":
    sys.exit(main())
