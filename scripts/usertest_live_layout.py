#!/usr/bin/env python3
"""Live-style track headers + Main at the bottom + clip gain slider: user test and A/B over MCP
-> docs/tests/live-layout/.

Jorik: "make the ableton like layout behave exactly the same like the layout of the channel
controls to the left / main on the bottom". Two 3DAW builds run the same tasks in the
Arrange + Session layout, each in its own scratch HOME (`--no-audio --no-plugin-scan`):

  A = the previous build (main before this branch)      --before
  B = this branch                                        --bin

Tasks (each A vs B, steps / time / correct, plus what Live does after its manual):
  1. Main with 20 tracks: is it on screen without scrolling, at the bottom, below the returns?
  2. Fold a track and unfold it to the height it had.
  3. Size a track to Live's next lane height (68 -> 85 pt) by dragging its lower edge.
  4. Solo six adjacent tracks.
  5. Hide the return tracks / show the I/O row (Live: Cmd+Opt+R / Cmd+Opt+I).
  6. Main's header controls (Live: no activator, solo or arm on Main; no arm on returns).
  7. Set a clip's gain to -7.5 dB (clip bar).
Plus B-only checks: Option-drag sizes every track, Cmd-click toggles a header, the dock keeps
its place while the tracks scroll, typed gain Esc / Return, double-click 0 dB.

    python3 -I scripts/usertest_live_layout.py [--bin zig-out/bin/3daw] [--before path/to/old/3daw]
"""
import argparse, glob, math, os, shutil, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402

N_TRACKS = 20


def build_song(S):
    """20 audio tracks (one clip on the first), two returns; returns the ids."""
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    bpm = pj.get("tempo_bpm", 120)
    p = os.path.join(S.scratch, "loop.wav")
    write_wav(p, synth("drums", seconds=4.0, bpm=bpm))
    media = m.call("media_import", path=p)["media"]
    tracks = []
    for k in range(N_TRACKS):
        tracks.append(m.call("track_add", name=f"Track {k + 1}")["created"])
    q = 705600
    clip = m.call("clip_add", track=tracks[0], media=media, start=0, length=8 * q, name="loop")["created"]
    rets = []
    for name in ("A-Reverb", "B-Delay"):
        r = m.call("track_add", name=name)["created"]
        m.call("track_set_role", track=r, role="ret")
        rets.append(r)
    tr = m.call("project_get")["tracks"]
    main = next(t["id"] for t in tr if t.get("role") == "main")
    return tracks, rets, main, clip


def node(S, nid, tree=None):
    return (tree or S.tree()).get(nid)


def vis(n):
    return bool(n) and n.get("states", {}).get("visible", n.get("visible", False))


def centre(n):
    x, y, w, h = n["bounds"]
    return x + w / 2, y + h / 2


def mclick(S, nid, **mods):
    """A click with modifiers held (ui_drag from = to)."""
    x, y = centre(node(S, nid))
    S.m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y}, "modifiers": mods, "steps": 1})


def hclick(S, tid, **mods):
    """Click a track's name (the header's centre is its volume slider)."""
    x, y, w, h = node(S, f"arrangement.track.{tid}.header")["bounds"]
    px, py = x + 60, y + 10
    if mods:
        S.m.call("ui_drag", **{"from": {"x": px, "y": py}, "to": {"x": px, "y": py}, "modifiers": mods, "steps": 1})
    else:
        S.m.call("ui_click", x=px, y=py)


def header_h(S, tid):
    n = node(S, f"arrangement.track.{tid}.header")
    return n["bounds"][3] if n else None


def track(S, tid):
    return next(t for t in S.m.call("project_get")["tracks"] if t["id"] == tid)


def clip_gain(S, cid):
    for t in S.m.call("project_get")["tracks"]:
        for c in t.get("clips", []):
            if c["id"] == cid:
                return c.get("gain_db", 0.0)
    return None


def run(S, which, R):
    """Runs every task on one build. R[task] = {steps, seconds, correct, ...}."""
    try:
        run_tasks(S, which, R)
    except Exception:
        import traceback
        traceback.print_exc()
        raise


def run_tasks(S, which, R):
    m = S.m
    tracks, rets, main, cid = build_song(S)
    time.sleep(0.3)
    t = S.tree()
    arr = node(S, "arrangement", t)["bounds"]
    arr_bottom = arr[1] + arr[3]
    S.shot(f"{which}-20-tracks")

    # 1 ------------------------------------------------------------ Main on screen
    mh = node(S, f"arrangement.track.{main}.header", t)
    r0 = node(S, f"arrangement.track.{rets[0]}.header", t)
    last = node(S, f"arrangement.track.{tracks[-1]}.header", t)
    on_screen = vis(mh) and mh["bounds"][1] + mh["bounds"][3] <= arr_bottom + 0.5
    below_returns = bool(r0) and mh["bounds"][1] >= r0["bounds"][1] + r0["bounds"][3] - 0.5
    beyond = max(0.0, (mh["bounds"][1] + mh["bounds"][3]) - arr_bottom) if mh else None
    R["main"] = {"label": f"{which}: find Main with 20 tracks", "on_screen": on_screen, "below_returns": below_returns, "main_y": mh["bounds"][1] if mh else None,
                 "arr_bottom": arr_bottom, "scroll_needed_pt": round(beyond or 0, 1),
                 "steps": [] if on_screen else [f"scroll down {round(beyond)} pt (≈{math.ceil(beyond / 40)} wheel notches)"],
                 "seconds": 0.0, "correct": on_screen and below_returns,
                 "last_track_visible": vis(last) and last["bounds"][1] < arr_bottom}
    if which == "B":
        S.check("1 main", "main.on_screen", on_screen, f"Main header y {mh['bounds'][1]:.0f}, arrangement bottom {arr_bottom:.0f}")
        S.check("1 main", "main.below_returns", below_returns, f"return A ends {r0['bounds'][1] + r0['bounds'][3]:.0f}, Main starts {mh['bounds'][1]:.0f}")
        sel = node(S, "arrangement.track_selection", t)["value"]
        S.check("1 main", "main.docked_flag", sel.get("docked") is True, f"dock top {sel.get('dock_top')}, dock height {sel.get('dock_h')}")
        add = node(S, "arrangement.add_track", t)
        S.check("1 main", "add_track.above_returns", add["bounds"][1] < r0["bounds"][1] or not vis(add), f"+ Track y {add['bounds'][1]:.0f} (visible {vis(add)}), returns start {r0['bounds'][1]:.0f}")
        sw = [node(S, f"arrangement.view_switch.{k}", t) for k in ("io", "sends", "returns", "mixer")]
        S.check("1 main", "view_switches.under_main", all(vis(x) for x in sw) and all(x["bounds"][1] >= mh["bounds"][1] + mh["bounds"][3] - 1 for x in sw), "I/O · S · R · M under Main")
    # reset any height change before the next task (H above only on B; A never pressed it)

    # 2 ------------------------------------------------------------ fold / unfold Track 2
    tid = tracks[1]
    h0 = header_h(S, tid)
    tm = Timer(f"{which}: fold Track 2, then unfold")
    fold = node(S, f"arrangement.track.{tid}.header.fold")
    if fold and vis(fold):
        tm.step("click fold triangle")
        m.call("ui_click", id=f"arrangement.track.{tid}.header.fold")
        hf = header_h(S, tid)
        S.shot(f"{which}-folded")
        tm.step("click fold triangle")
        m.call("ui_click", id=f"arrangement.track.{tid}.header.fold")
        hu = header_h(S, tid)
    else:  # no fold on plain tracks: drag the lower edge to the minimum and back
        tm.step("select + U (does nothing on a plain track)")
        hclick(S, tid)
        m.call("ui_key", key="u")
        hk = header_h(S, tid)
        tm.step("drag lower edge up to the minimum")
        rid = f"arrangement.track.{tid}.header.resize"
        x, y = centre(node(S, rid))
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y - 80}, "steps": 6})
        hf = header_h(S, tid)
        S.shot(f"{which}-folded")
        tm.step("drag lower edge back down by eye")
        x, y = centre(node(S, rid))
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y + (h0 - hf) + 3}, "steps": 6})  # a person misses by a few pt
        hu = header_h(S, tid)
        R["fold_u_key_changed"] = hk != h0
    tm.stop()
    R["fold"] = dict(tm.as_dict(hf is not None and hf <= 24 and hu == h0), h0=h0, folded=hf, unfolded=hu)
    if which == "B":
        S.check("2 fold", "fold.title_row", hf is not None and hf <= 24, f"{h0:.0f} -> {hf:.0f} pt")
        S.check("2 fold", "fold.restores", hu == h0, f"unfolded to {hu:.0f} pt (was {h0:.0f})")
        hclick(S, tracks[2])
        m.call("ui_key", key="u")
        hu3 = header_h(S, tracks[2])
        m.call("ui_key", key="u")
        S.check("2 fold", "fold.u_key", hu3 is not None and hu3 <= 24 and header_h(S, tracks[2]) == h0, f"U: {h0:.0f} -> {hu3:.0f} -> {header_h(S, tracks[2]):.0f} pt")

    # 3 ------------------------------------------------------------ size to Live's 85 pt
    tid = tracks[3]
    h0 = header_h(S, tid)
    rid = f"arrangement.track.{tid}.header.resize"
    tm = Timer(f"{which}: drag Track 4's lower edge about 20 pt down")
    tm.step("drag lower edge")
    x, y = centre(node(S, rid))
    m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y + 20}, "steps": 6})
    h1 = header_h(S, tid)
    tm.stop()
    R["height"] = dict(tm.as_dict(h1 is not None and h1 % 17 == 0), h0=h0, h1=h1)
    if which == "B":
        S.check("3 height", "height.17pt_step", h1 == 85, f"{h0:.0f} + 20 pt drag -> {h1:.0f} pt (Live's lane heights: 17 / 34 / 51 / 68 / 85)")
        x, y = centre(node(S, rid))
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y + 17}, "modifiers": {"alt": True}, "steps": 6})
        hs = {tid2: header_h(S, tid2) for tid2 in tracks[:6]}
        S.check("3 height", "height.option_drag_all", len(set(hs.values())) == 1 and list(hs.values())[0] == 102, f"Option-drag: tracks 1–6 now {sorted(set(hs.values()))} pt")
        S.shot("B-option-drag-all")
        x, y = centre(node(S, f"arrangement.track.{tracks[0]}.header.resize"))  # back to 68 pt (Track 1's edge stays on screen)
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y - 34}, "modifiers": {"alt": True}, "steps": 6})
        S.check("3 height", "height.option_drag_back", all(header_h(S, k) == 68 for k in tracks[:6]), f"Option-drag back: {sorted(set(header_h(S, k) for k in tracks[:6]))} pt")

    # 4 ------------------------------------------------------------ solo six adjacent tracks
    six = tracks[1:5]
    tm = Timer(f"{which}: solo Tracks 2–5")
    if which == "B":
        tm.step("click Track 2's name")
        hclick(S, six[0])
        tm.step("Shift-click Track 5's name")
        hclick(S, six[-1], shift=True)
        tm.step("S")
        m.call("ui_key", key="s")
    else:
        tm.step("click S on Track 2")
        m.call("ui_click", id=f"arrangement.track.{six[0]}.header.solo")
        for k in six[1:]:
            tm.step("Cmd-click S (exclusive solo)")
            mclick(S, f"arrangement.track.{k}.header.solo", cmd=True)
    tm.stop()
    sol = [track(S, k).get("solo") for k in tracks]
    ok = all(sol[1:5]) and not any(sol[:1] + sol[5:])
    R["solo"] = tm.as_dict(ok)
    S.shot(f"{which}-solo-2-5")
    if which == "B":
        S.check("4 select", "solo.range", ok, f"soloed: {[i + 1 for i, s in enumerate(sol) if s]}")
        hclick(S, six[2], cmd=True)  # drop Track 4
        selv = node(S, "arrangement.track_selection")["value"]["tracks"]
        S.check("4 select", "select.cmd_toggle", six[2] not in selv and len(selv) == 3, f"selection after Cmd-click on Track 4: {len(selv)} tracks")
        m.call("ui_click", id=f"arrangement.track.{six[0]}.header.mute")  # activator of a selected track: all five
        muted = [track(S, k).get("mute") for k in six]
        S.check("4 select", "activator.all_selected", muted == [True, True, False, True], f"activator on Track 2 switched off tracks {[six.index(k) + 2 for k, mu in zip(six, muted) if mu]}")
        m.call("ui_click", id=f"arrangement.track.{six[0]}.header.mute")
        m.call("ui_key", key="s")  # unsolo

    # 5 ------------------------------------------------------------ view switches
    before = vis(node(S, f"arrangement.track.{rets[0]}.header"))
    tm = Timer(f"{which}: hide the return tracks (Cmd+Opt+R)")
    tm.step("Cmd+Opt+R")
    m.call("ui_key", key="r", cmd=True, alt=True)
    tm.stop()
    after = vis(node(S, f"arrangement.track.{rets[0]}.header"))
    R["returns"] = tm.as_dict(before and not after)
    S.shot(f"{which}-returns-hidden")
    m.call("ui_key", key="r", cmd=True, alt=True)

    def io_node():  # before D117 one `header.io` row; since D117 an I/O column (input type, output …)
        return node(S, f"arrangement.track.{tracks[0]}.header.io") or node(S, f"arrangement.track.{tracks[0]}.header.input_type")
    io0 = vis(io_node())
    m.call("ui_key", key="i", cmd=True, alt=True)
    io = io_node()
    toggled = vis(io) != io0
    R["io"] = {"label": f"{which}: toggle the I/O row (Cmd+Opt+I)", "steps": ["Cmd+Opt+I"], "seconds": None, "correct": toggled}
    S.shot(f"{which}-io-toggled")
    m.call("ui_key", key="i", cmd=True, alt=True)
    if which == "B":
        S.check("5 switches", "returns.hide_show", before and not after and vis(node(S, f"arrangement.track.{rets[0]}.header")), "Cmd+Opt+R hides the returns, again shows them")
        S.check("5 switches", "io.row", toggled and vis(io_node()) == io0, f"Cmd+Opt+I toggles the I/O on Track 1 ({'shown' if io0 else 'hidden'} by default since D117: {'shown' if io0 else 'hidden'} → {'shown' if vis(io) else 'hidden'} → back)")
        m.call("ui_click", id="arrangement.view_switch.mixer")
        g = node(S, f"arrangement.track.{tracks[0]}.header.gain")
        S.check("5 switches", "mixer.switch_hides_volume", not vis(g), "M switch: volume + pan hidden")
        m.call("ui_click", id="arrangement.view_switch.mixer")
        m.call("ui_click", id="arrangement.view_switch.sends")
        sd = node(S, f"arrangement.track.{tracks[0]}.header.send.{rets[0]}")
        S.check("5 switches", "sends.switch", not vis(sd), "S switch: send row hidden")
        m.call("ui_click", id="arrangement.view_switch.sends")

    # 6 ------------------------------------------------------------ Main / return controls
    t = S.tree()
    # present at all (Main may be scrolled off screen in A)
    main_ctl = [k for k in ("mute", "solo", "arm") if node(S, f"arrangement.track.{main}.header.{k}", t) is not None]
    ret_arm = node(S, f"arrangement.track.{rets[0]}.header.arm", t) is not None
    R["controls"] = {"label": f"{which}: controls on Main / return headers", "steps": [], "seconds": None,
                     "correct": not main_ctl and not ret_arm, "main": main_ctl, "return_arm": ret_arm}
    if which == "B":
        S.check("6 controls", "main.no_activator_solo_arm", not main_ctl, f"Main shows {main_ctl or 'name, automation, volume, pan'}")
        S.check("6 controls", "return.no_arm", not ret_arm, "return track: activator + solo, no arm")
        act = node(S, f"arrangement.track.{tracks[0]}.header.mute", t)
        S.check("6 controls", "activator.lit_when_playing", act.get("name") == "Track activator" and act.get("states", {}).get("checked") is True, f"{act.get('name')} checked={act.get('states', {}).get('checked')}")

    # 7 ------------------------------------------------------------ clip gain -7.5 dB
    cx, cy, cw, ch = node(S, f"arrangement.track.{tracks[0]}.clip.{cid}")["bounds"]
    m.call("ui_click", x=cx + cw / 2, y=cy + 6)  # the title strip selects the clip (Live)
    time.sleep(0.2)
    t = S.tree()
    tm = Timer(f"{which}: set the clip's gain to -7.5 dB")
    if vis(node(S, "clip_bar.gain", t)):
        tm.step("click the Gain slider")
        m.call("ui_click", id="clip_bar.gain")
        tm.step("type -7.5")
        m.call("ui_type", text="-7.5")
        S.shot(f"{which}-gain-typing")
        tm.step("Return")
        m.call("ui_key", key="return")
    else:
        for _ in range(8):
            tm.step("click Gain −")
            m.call("ui_click", id="clip_bar.gain_down")
    tm.stop()
    g = clip_gain(S, cid)
    R["gain"] = dict(tm.as_dict(abs((g or 0) + 7.5) < 0.01), result_db=g)
    S.shot(f"{which}-gain-set")
    if which == "B":
        S.check("7 gain", "gain.typed", abs(g + 7.5) < 0.01, f"typed -7.5 -> {g} dB")
        m.call("ui_click", id="clip_bar.gain")
        m.call("ui_type", text="3")
        m.call("ui_key", key="escape")
        S.check("7 gain", "gain.escape_cancels", abs(clip_gain(S, cid) + 7.5) < 0.01, f"Esc keeps {clip_gain(S, cid)} dB")
        m.call("ui_drag", **{"from": {"id": "clip_bar.gain"}, "to": {"x": centre(node(S, "clip_bar.gain"))[0] + 9, "y": centre(node(S, "clip_bar.gain"))[1]}, "steps": 6})
        gd = clip_gain(S, cid)
        S.check("7 gain", "gain.drag", -4 < gd < -2, f"drag 9 pt right: -7.5 -> {gd} dB (0.5 dB per pt)")
        m.call("ui_double_click", id="clip_bar.gain")
        S.check("7 gain", "gain.double_click_zero", clip_gain(S, cid) == 0, f"double-click -> {clip_gain(S, cid)} dB")
        wf = node(S, f"arrangement.track.{tracks[0]}.clip.{cid}")
        S.check("7 gain", "gain.in_tree", wf is not None and "gain_db" in (wf.get("value") or {}), "clip node carries gain_db (the waveform follows it)")
        S.shot("B-gain-final")
        fit_check(S, tracks, main)


def fit_check(S, tracks, main):
    """H (fit every track) shrinks the scrolling tracks; the dock keeps its place."""
    m = S.m
    mh = node(S, f"arrangement.track.{main}.header")
    hclick(S, tracks[0])
    m.call("ui_key", key="h")
    t2 = S.tree()
    mh2 = node(S, f"arrangement.track.{main}.header", t2)
    last2 = node(S, f"arrangement.track.{tracks[-1]}.header", t2)
    S.check("1 main", "dock.stays_on_fit", abs(mh2["bounds"][1] + mh2["bounds"][3] - (mh["bounds"][1] + mh["bounds"][3])) < 1 and vis(last2), f"H fits every track: Main bottom {mh2['bounds'][1] + mh2['bounds'][3]:.0f} (was {mh['bounds'][1] + mh['bounds'][3]:.0f}), Track 20 visible {vis(last2)}")
    S.shot("B-fit-height-H")


LIVE = {  # what Live 12 does, from its manual (§6.9, §18.2, §18.4, §6.15, §8.4.7); not measured on screen
    "main": "Returns and Main sit at the bottom end of the Arrangement (§18.4); 0 steps",
    "fold": "Unfold Track button next to the name (§6.9), U on the selection; 2 clicks",
    "height": "drag the split line under the track (§6.9); lane heights in saved sets are multiples of 17 pt (R18 §2.3)",
    "solo": "click a title bar, Shift-click the last (§18.2), S; 3 steps",
    "returns": "View menu / Cmd+Opt+R shows or hides return tracks (§18.4); 1 step",
    "io": "Arrangement Track Controls ▸ In/Out (§6.15), Cmd+Opt+I; 1 step",
    "controls": "Main has volume, pan, cue controls only; returns have no arm (§18.4)",
    "gain": "Gain slider in the audio Clip View, calibrated in dB (§8.4.7): click, type, Return; 3 steps",
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--before", required=True, help="3daw built from the commit before this branch")
    ap.add_argument("--out", default="docs/tests/live-layout")
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    tmp_a = os.path.join(out, "_a")
    RA, RB = {}, {}
    with Session("live-layout", tmp_a, a.before) as SA:
        run(SA, "A", RA)
    a_crash = [r for r in SA.rows if not r["pass"]]
    a_shots = sorted(glob.glob(os.path.join(tmp_a, "shots", "*.png")))
    with Session("live-layout", out, a.bin) as S:
        run(S, "B", RB)
    for f in a_shots:  # previous build's shots next to this build's
        shutil.move(f, os.path.join(out, "shots", os.path.basename(f).replace("-A-", "-A-", 1)))
        S.shots.append(os.path.basename(f))
    S.shots.sort()
    shutil.rmtree(tmp_a, ignore_errors=True)
    S.check("harness", "A.ran_clean", not a_crash, "previous build: " + ("ran to the end, no crash report" if not a_crash else str(a_crash)))
    S.data["A"], S.data["B"] = RA, RB
    names = {"main": "Main with 20 tracks: on screen, below the returns", "fold": "Fold Track 2 and unfold it", "height": "Drag Track 4 to Live's next lane height (68 → 85 pt)",
             "solo": "Solo Tracks 2–5", "returns": "Hide the return tracks", "io": "Show the I/O row", "controls": "Main / return header controls", "gain": "Clip gain to −7.5 dB"}
    for k, title in names.items():
        A, B = RA.get(k, {}), RB.get(k, {})
        def side(x, lab):
            return {"label": x.get("label", lab), "steps": x.get("steps", []), "seconds": x.get("seconds"), "correct": x.get("correct")}
        metrics = {kk: f"A {A.get(kk)} · B {B.get(kk)}" for kk in set(A) | set(B) if kk not in ("label", "steps", "seconds", "correct")}
        metrics["Live"] = LIVE[k]
        ok_b, ok_a = B.get("correct"), A.get("correct")
        verdict = ("B matches Live; A did not." if ok_b and not ok_a else "Both correct; " + ("B takes fewer steps." if len(B.get("steps", [])) < len(A.get("steps", [])) else "same steps.") if ok_b and ok_a else "B is not correct: see the checks.")
        S.ab(title, side(A, "A"), side(B, "B"), verdict, metrics)
    findings = [
        "Reading of the request: the Live-style workspace already had the headers on the LEFT (3DAW keeps them left, unlike Live's right-hand headers; R1 Q3 / R18 open question 2), so the change is to make that left column behave like Live's track headers and to put Main at the bottom as in Live. The 3DAW Default and the other layouts are unchanged.",
        "Before: Main and the returns scrolled with the tracks and '+ Track' sat under Main; with 20 tracks Main was off screen. Now Returns + Main are docked at the bottom (they never scroll), '+ Track' is the drop area after the last track, and the view switches I/O · S · R · M sit under Main.",
        "Before: ⌘⌥I / ⌘⌥S / ⌘⌥R / ⌘⌥M were bound in the preset but did nothing (their targets are header sections, not areas). They now switch the I/O row, the send row, the return tracks and volume + pan.",
        "Not done (needs core work, not this thread): input/output routing choosers and monitoring In/Auto/Off (the core has no per-track audio input, output or monitor state; the I/O row is a readout), the Track Delay section (no track delay in the core), Live's separate bottom Mixer for the Arrangement.",
        "Live facts come from the public Live 12 manual (§6.9, §6.15, §18.2, §18.4, §8.4.7) and R18's measurements; Live was not running on this Mac, so its numbers in the A/B are the manual's steps, not a timed run.",
    ]
    return S.write_report(
        "Live-style track headers, Main at the bottom, clip gain slider",
        f"Song: {N_TRACKS} audio tracks (a drum loop on Track 1), two return tracks and Main, in the Arrange + Session layout at 1440 × 900. A = the build before this branch, B = this branch; both driven the same way over MCP (ui_click / ui_drag / ui_key / ui_type go through the OS event queue). 'Live' is what Live 12's manual describes.",
        findings)


if __name__ == "__main__":
    sys.exit(main())
