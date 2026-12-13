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
    findings = [
        "**Fixed (D153):** a range moved by the arrows or by a drag cleared its whole destination on every track, also where the range was empty, so a partly empty range erased clips it only passed over with empty space. Now only what the moved clip parts cover is replaced (core `moveRange`), and the same for ⌥-drag copies of a range (`copyRangeTo`).",
        "**Fixed (D151):** automation inside a moved range moved as bare points: the envelope was not cut at the range edges, so the outside parts changed shape (a ramp through an edge was bent), the moved part lost the values at its edges, and what it landed on lost its own points over a wider span. Now every envelope is cut exactly at the range edges and where it lands (new `core/arrange_auto.zig`): breakpoints with the envelope's own values, re-tensioned curves; the moved part equals the original part, shifted, and the outside reads exactly as before (renders identical to the sample). ↑/↓ used to leave the automation behind; it now goes to the same parameter on the target track (Notes).",
        "**Fixed (D152):** a plain clip drag (audio or MIDI) left the clip overlapping the one it was dropped on. Now the dropped clip wins on release: the covered part goes, the uncovered sides stay as separate clips with their own audio; moving it away does not bring it back; ⌘Z does. The drop, the cut, the automation Follow (D31) and a Shuffle butt are one undo step (Follow and the butt used to be extra steps). Arrow moves and ⌥-drag copies already replaced what they covered.",
        "**Added (D154 / draft B.16, H.47, H.53):** dropping clips or a range below the last track puts them on a new track of their kind; Shift+wheel scrolls the arrangement sideways; double-clicking an empty MIDI lane makes a clip of one grid step. MCP: `ui_scroll` (wheel / pinch through the input queue) and `arrange_edit.new_tracks`.",
        "**Fixed (D162):** ⌘L with a time selection set the brace and then toggled the switch (two requests), did nothing useful with ⌘-clicked clips (it only toggled the switch), and none of it could be undone: the loop brace and switch lived only in the transport, not in the song. They are song state now (`Project.loop_start/loop_end/loop_on`, one `set_loop` command): saved with the project, shared with peers, undone like any edit. ⌘L sets the brace to exactly the time selection, or to the selected clips' joint span, and switches the loop on in one undo step; a brace drag is one step too. The engine follows the project's loop after every edit, undo, redo or peer change.",
        "**Added (D163):** the Export Audio sheet gets a Render Range row (Time Selection / Loop / Whole Song; the loop brace counts when it exists, on or off). Rendered Track defaults to Main; before, a selection over two or more tracks preselected Selected Tracks Only. Selected Tracks Only means the selection's tracks, or else the selected track. Checked offline: the export is exactly the selection's length, and with All Individual Tracks the track files sum to the Main file to −147 dBFS (32-bit float rounding).",
        "**D168 (Export Audio dialog, Live's layout tidied):** the sheet now follows the groups of Live's Export Audio/Video dialog in Live's order (from the Live 12 manual, `docs/research/R10-formats.md` §2.1): **Selection** (Rendered Track, Render Start, Render Length), **Rendering Options** (Include Return and Main Effects, Render as Loop, Convert to Mono, Normalize, Create Analysis File, Sample Rate), **Encode PCM** (Encode PCM, File Type, Bit Depth, Dither Options), **Encode MP3**, **Video** (Create Video, shown greyed: 3DAW has no video clips). The many-option settings are pop-up choosers like Live's instead of rows of chips. 3DAW's additions sit where Live would put them: Render Range (D163) between Rendered Track and Render Start, MP3 bitrate under Encode MP3. Two columns (Selection + Rendering Options | Encode PCM + MP3 + Video) whenever the sheet is ≥ 620 pt wide (every supported window, 800 pt and up), one column below that; the sheet never runs past the window (max height = window − 56 pt, it clips). Before / after: `d168/before-1440x900.png`, `d168/after-*.png`. The headless responsive test opens it with a chooser at all 7 ladder sizes: nothing outside, nothing tiny, no overlaps. Not verified against Live itself (no Live in this thread): Live's exact column split and heading names may differ; the groups and their order are the manual's.",
        "**D167 (collapsing value controls):** one shared rule in `layout/widgets.zig`: a number field or slider narrower than 30 pt (where its value no longer fits) is drawn as one glyph, a letter over a fill showing the value. That covers every `sliderLeaf`, parameter bar and the track header's Volume (V) and Pan (P) in both header looks. A drag on a glyph maps horizontal = fine (×0.2), vertical = coarse (×1, the normal speed); ⇧ is still finer; click-to-type and Delete-to-reset work as on the full field. The tree marks such controls (`\"glyph\":true`) and the Info line explains the gesture. In the shipped layouts at all 7 ladder sizes nothing is narrow enough today (the responsive test prints `glyphs 0` everywhere), so the glyph appears when a field is squeezed: a narrow track header (tested), a narrow panel. Lowering the header column's 150 pt minimum, now that fields collapse instead of becoming unreadable, would make it reachable in the arrangement; that is Jorik's call.",
        "**Jorik's audio app, studied (read-only, `~/Desktop/code/iori/audio/`):** it has **no** control that collapses to a glyph, and its fine / coarse is not \"horizontal fine, vertical coarse\". In the synth a value is dragged vertically and moving the finger sideways makes that drag finer (`t/synth.html:467`: gain 1/(1+|dx|/30)). The metronome uses one axis per parameter (horizontal tempo, vertical beat count) with an axis lock (`t/metro.html:195`). D167 is implemented as Jorik worded it. Ideas from the app worth considering for 3DAW, **not implemented**, each needing his OK: (1) sideways offset as a continuous fine control, no modifier needed (`t/synth.html:467`); (2) the distance from a rotary control sets its gear ×1 / ×0.2 / ×0.04 (`t/metro.html:196`); (3) an axis lock with dead zones so one glyph can carry two meanings safely (`t/metro.html:195`); (4) round coarse drags on release (`t/metro.html:199`); (5) a tap without movement opens a wheel of musically sensible steps (semitones, E24 cutoffs, 1-2-5 times) instead of a text field (`t/synth.html:402-421`, `wheel.js`); (6) the glyph's size or colour encodes its value and category (`t/synth.html:551`); (7) the live value replaces the label while dragging (`t/synth.html:559`); (8) Cancel always restores the value from before the gesture (`t/synth.html:481`); (9) a one-time ghost-hand hint shown when a gesture first matters or after a failed try, dismissed by doing it (`shared.js:318-382`); (10) pop-ups that never cover reserved areas (`wheel.js:146-150`).",
        "Engine tests: core `arrange_auto` (envelope cut and move exact to 1e-4 incl. curves and steps, one undo step; ↑/↓ lanes onto the target's volume, a missing device parameter stays), core `arrange` (D118 move and ⌥-copy tests updated to the cut envelopes); UI `live_workflow_test` (→×3 over audio/MIDI/automation sticking out both sides with undo/redo fingerprints, ↓ with automation, drag/arrow/⌥-drag overlaps partly/inside/covering, partly empty ranges by keys and by drag, drop below the last track, wheel/Shift/⌘/pinch, trim vs ⌘ vs Shift-stretch).",
    ]
    try:
        with Session("arr-moves", a.out, a.bin, args=("--offscreen", "--prefs", prefs)) as S:
            run(S, prefs, findings)
    finally:
        shutil.rmtree(prefs_root, ignore_errors=True)
    return S.write_report(
        "D151–D154, D162–D163, D167–D168: moving material, gestures, ⌘L, Export dialog, collapsing controls (Live)",
        "Song at 120 BPM: Drums and Bass (16 beats of audio each, one sine burst per beat at its own pitch, so every sample is traceable to its source position), Keys (a MIDI clip 0..16 with one note per beat), Perc (two clips: 0..4 and 8..16), Drums with a volume ramp. The Arrange + Session layout zoomed to the song. Every input goes through the OS event queue (ui_drag / ui_click / ui_key). Behaviour per D118, D144, D151–D153; Live 12 manual only (clean-room). The full write-up with what could not be verified against Live is `report.md`'s Notes section.",
        findings,
        notes=NOTES)


NOTES = [
    "**Not verified against Live (no Live in this pass; clean-room).** (1) Stepping a range with the arrow keys is one edit per press, so each step's moved part covers the next grid step of whatever lies there, including the part of its own clip that stuck out of the range (D152): three → on 5..7 leave the right-hand rest of each clip from 10 beats on. The manual describes nudging as repeated edits with no floating selection, so this should match, but it was not compared. (2) The span a moved range leaves behind has no automation of its own; 3DAW draws a straight line between the envelope's values at its two edges (with a breakpoint kept at each edge, the automation outside the range is unchanged to the sample). Live might leave a step or hold a value there instead. (3) Exponential curve segments cut at a range edge keep their exact shape (the tension is rescaled to the cut part); S-curve and stair-step segments keep their shape type and are exact only at the breakpoints. (4) A MIDI note that starts before a cut and runs across it stays in the left part (cut off at the clip end); the right part does not play it, as with ⌘E. Live may shorten or split such a note instead.",
    "**↑/↓ and automation (D151):** each automated parameter goes to the same parameter on the target track: the track's own volume, pan or MIDI CC, or a device parameter when the target has the same device (same kind; for a plug-in, the same plug-in) at the same position in the chain. On the target, the parameter keeps its own value outside the range: its envelope if it has one, otherwise its current setting (a lane is created with breakpoints at the range edges). **When the target lacks the parameter** (no such device there), that lane is not moved: it stays on the source track untouched, so nothing is invented or lost, and the clips move without it. The same happens when the target has the parameter but neither an envelope nor a value core can read (an unautomated EQ band, plug-in parameter or MIDI CC on the target): core cannot place the target's own value outside the range, so the lane stays put. Live itself may simply never carry automation between tracks; this was not checked.",
    "**Moving clips (not ranges) and automation:** dragging a single clip carries the automation under it on its own track (D31 Follow, now in the same undo step as the drag). Moving selected clips with the arrow keys or as a multi-clip drag does not carry automation. With Lock Envelopes off, Live probably moves the envelopes in both cases; this is outside D151 (which is about ranges) and is left for the timeline/clip spec.",
    "**⌘D on a time selection** still clears the whole destination (empty space included) and copies automation points without the edge cuts. That is a duplicate, not a move, so D153/D151 were not applied to it here; the spec should say whether they should be.",
    "**Draft `docs/arrangement-ux-draft.md` §B (moving), today:** B.10 drag by the title bar, grid snap, ⌘ held during the drag bypasses it: works (a ⌘ press on a clip is Live's ⌘-click, add to the selection). B.11 dragging a range's body moves only the range, cut at the edges: works. B.12 ←/→ one grid step: works. B.13 (?) ↑/↓ move to the track above/below: what 3DAW does (D118), unchanged; in the Clip View note editor ↑/↓ transpose. B.14 D152/D153: fixed here. B.15 clips move only onto tracks of their kind: works (a drag over the wrong kind keeps the last valid track). B.16 drop below the last track = a new track: **added here** (audio or MIDI to match, before the returns, one undo step, for single clips, selected clips and ranges, ⌥ copies too).",
    "**Draft §H (mouse, wheel, shortcuts), today:** H.47 wheel scrolls up/down, Shift+wheel sideways: **Shift+wheel added here** for the arrangement (the note editor already had it; the sample editor scrolls sideways with any wheel). H.48 (?) ⌘+wheel / pinch zoom around the pointer: already so (also ⌥+wheel over the lanes zooms); unchanged. H.49 (?) ⌥+wheel over a track changes its height: today ⌥+wheel over the track headers scales all tracks' heights, over the lanes it zooms; unchanged. H.50 (?) wheel over knobs/sliders: effect, drum-pad, reverb, EQ and plug-in panel controls take the wheel (Shift fine); the track header's volume/pan number boxes do not; unchanged. H.51 (?) drag up/down with Shift fine: volume/pan/knobs do (Shift = ×0.1); ⌘ fine is not there; unchanged. H.52 click + Delete resets, double-click a number box types a value: **done here for the track volume and pan fields** (a click without a drag or a double-click types a value: Return sets it, Esc cancels, Delete with nothing typed resets to 0 dB / centre, ⌘ chords still work; before, double-click reset them and a click did nothing). Clip gain already worked this way; device knobs and other number boxes are not changed (follow-up). H.53 double-click an empty MIDI lane = an empty clip of one grid step: **changed here** (was one bar at the bar start; now the grid cell under the pointer). H.54 context menus: right-click menus exist for clips, lanes, selections and panels; the Report item is another thread's. H.55 hint line + shortcuts in menus: the Info view shows each control's name and actions on hover, and the arrangement context menu shows shortcuts (Cut ⌘X … Consolidate ⌘J); tooltips do not list modifier gestures (⌥-drag, ⌘ no-snap, Shift-stretch) yet.",
    "**Clip View gestures, today:** note editor: ⌥-drag duplicates notes, ⌘ bypasses snapping (View.snap), the wheel over a note sets its velocity (Shift fine, D93), ⌘/⌥+wheel zooms around the pointer, Shift+wheel scrolls sideways, plain wheel scrolls the keys; edge drags trim notes. Sample editor: wheel scrolls in time, ⌘/⌥+wheel zooms around the pointer. These are covered by the existing view tests (piano roll D93, M5 zoom) and were not changed.",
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
    gestures(S, tD, tB, tK, tP, p1)
    loop_and_export(S, tD, tB, tK, tP, cD)
    dialog_sizes(S, prefs)


def gestures(S, tD, tB, tK, tP, p1):
    """D154 (draft B, H): the mouse, wheel and modifier gestures in the arrangement."""
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    time.sleep(0.3)

    def proj():
        return m.call("project_get")

    def clips(t, pj=None):
        tr = next(x for x in (pj or proj())["tracks"] if x["id"] == t)
        return sorted(tr.get("clips", []), key=lambda c: c["start"])

    def settle():
        last, same, t0 = None, 0, time.time()
        while time.time() - t0 < 3:
            r = m.call("project_get").get("revision")
            same = same + 1 if r == last else 0
            if same >= 2:
                return
            last = r
            time.sleep(0.08)

    def tree():
        return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}

    def clip_node(cid, t=None):
        t = t or tree()
        return next((n for i, n in t.items() if i.endswith(f".clip.{cid}")), None)

    def undo(n=1):
        for _ in range(n):
            m.call("project_undo")
        settle()

    m.call("ui_click", x=200, y=860)
    m.call("ui_key", key="w")
    time.sleep(0.3)
    b = clip_node(p1)["bounds"]
    per_q = b[2] / 4.0
    x0 = b[0]
    yt = b[1] + 5
    s0 = strip(proj())

    # ⌘ while dragging bypasses the grid (draft B.10)
    m.call("ui_drag", **{"from": {"x": x0 + per_q * 0.5, "y": yt}, "to": {"x": x0 + per_q * 1.8, "y": yt}})
    settle()
    st = clips(tP)[0]["start"] / Q
    m.call("project_undo")
    settle()
    # ⌘ goes down after the press (a ⌘-press on a clip is Live's ⌘-click: add to the selection)
    m.call("ui_drag", **{"from": {"x": x0 + per_q * 0.5, "y": yt}, "to": {"x": x0 + per_q * 1.8, "y": yt}, "end_modifiers": {"cmd": True}})
    settle()
    sf = clips(tP)[0]["start"] / Q
    S.check("D154 gestures", "drag.snaps_cmd_bypasses", st == 1.0 and 1.1 < sf < 1.5, f"a 1.3-beat drag lands at beat {st:g} (grid); with ⌘ held at beat {sf:.3f} (off the grid)")
    undo()

    # edge drag trims; Shift at the edge stretches (warps)
    b = clip_node(p1)["bounds"]
    edge = (b[0] + b[2] - 1, b[1] + b[3] * 0.6)
    m.call("ui_drag", **{"from": {"x": edge[0], "y": edge[1]}, "to": {"x": edge[0] - per_q * 1.3, "y": edge[1]}})
    settle()
    c = clips(tP)[0]
    trim_ok = c["length"] == 3 * Q and c["offset"] == 0 and not c.get("warp", {}).get("on")
    S.check("D154 gestures", "edge.trim", trim_ok, f"right edge dragged 1.3 beats left: length {c['length'] / Q:g} beats (grid), offset {c['offset']}, warp {c.get('warp', {}).get('on')}")
    undo()
    m.call("ui_drag", **{"from": {"x": edge[0], "y": edge[1]}, "to": {"x": edge[0] + per_q * 2, "y": edge[1]}, "modifiers": {"shift": True}})
    settle()
    c = clips(tP)[0]
    S.check("D154 gestures", "edge.shift_stretches", c.get("warp", {}).get("on") and c["length"] > 5 * Q, f"Shift + right edge 2 beats right: length {c['length'] / Q:.2f} beats, warp {c.get('warp', {}).get('on')} (stretched, not trimmed)")
    S.shot("gesture-shift-stretch")
    undo()

    # ⌥-drag copies (D144) — section 3 covers it over other clips; here onto empty time
    m.call("ui_drag", **{"from": {"x": x0 + per_q * 0.5, "y": yt}, "to": {"x": x0 + per_q * 20.5, "y": yt}, "modifiers": {"alt": True}})
    settle()
    cs = [(c["start"] / Q, c["length"] / Q) for c in clips(tP)]
    S.check("D154 gestures", "alt_drag.copies", (0.0, 4.0) in cs and (20.0, 4.0) in cs, f"Perc clips after ⌥-drag to beat 20: {cs}")
    undo()

    # dropped below the last track: a new track (draft B.16)
    t = tree()
    rows = sorted((n["bounds"][1] + n["bounds"][3], i) for i, n in t.items() if i.startswith("arrangement.track.") and i.endswith(".header"))
    perc_h = t[f"arrangement.track.{tP}.header"]["bounds"]
    main_h = t.get("arrangement.track.1.header", {}).get("bounds")
    below = perc_h[1] + perc_h[3] + (min(30, (main_h[1] - perc_h[1] - perc_h[3]) / 2) if main_h and main_h[1] > perc_h[1] else 30)
    S.data["drop_below_y"] = {"perc_bottom": perc_h[1] + perc_h[3], "main_top": main_h and main_h[1], "y": below}
    n0 = len(proj()["tracks"])
    m.call("ui_drag", **{"from": {"x": x0 + per_q * 0.5, "y": yt}, "to": {"x": x0 + per_q * 2.5, "y": below}})
    settle()
    pj = proj()
    new = [x for x in pj["tracks"] if x["id"] not in (1, tD, tB, tK, tP) and any(c["id"] == p1 for c in x.get("clips", []))]
    S.check("D154 gestures", "drop_below.new_track", len(pj["tracks"]) == n0 + 1 and len(new) == 1 and new[0]["kind"] == "audio" and new[0]["clips"][0]["start"] == 2 * Q, f"tracks {n0} → {len(pj['tracks'])}; p1 on {[(x['name'], x['kind']) for x in new]}")
    S.shot("gesture-drop-below")
    undo()
    S.check("D154 gestures", "drop_below.one_undo_step", strip(proj()) == s0, "⌘Z: the new track and the move undone together")

    # double-click an empty MIDI lane: a clip of one grid step (draft H.53)
    kh = tree()[f"arrangement.track.{tK}.header"]["bounds"]
    m.call("ui_double_click", x=x0 + per_q * 18.5, y=kh[1] + kh[3] * 0.6)
    settle()
    kc = sorted(next(x for x in proj()["tracks"] if x["id"] == tK).get("midi_clips", []), key=lambda c: c["start"])
    g = (tree().get("arrangement.selection") or {}).get("value", {}).get("grid_ticks") or Q
    S.check("D154 gestures", "dblclick.midi_clip_one_grid_step", any(c["start"] == (18 * Q // g) * g and c["length"] == g for c in kc), f"Keys clips (start, length in beats): {[(c['start'] / Q, c['length'] / Q) for c in kc]}; grid {g / Q:g} beat")
    undo()

    # H.52: click the volume field, type -6, Return; Delete with nothing typed resets
    gid = f"arrangement.track.{tB}.header.gain"
    m.call("ui_click", id=gid)
    m.call("ui_type", text="-6")
    m.call("ui_key", key="enter")
    settle()
    g1 = next(x for x in proj()["tracks"] if x["id"] == tB)["gain_db"]
    m.call("ui_double_click", id=gid)
    m.call("ui_key", key="delete")
    settle()
    g2 = next(x for x in proj()["tracks"] if x["id"] == tB)["gain_db"]
    S.check("D154 gestures", "volume.type_and_delete", g1 == -6 and g2 == 0, f"Bass volume: click, type -6, Return → {g1:g} dB; double-click, Delete → {g2:g} dB")

    # wheel: vertical; Shift: sideways; ⌘ and pinch: zoom around the pointer (draft H.47, H.48)
    for i in range(10):
        m.call("track_add", name=f"Extra {i + 1}")
    settle()
    m.call("ui_key", key="w")
    time.sleep(0.2)
    p2 = clips(tP)[1]["id"]  # 8..16: not cut off by the lanes' left edge (tree bounds are clipped)
    b0 = clip_node(p2)["bounds"]
    px, py = b0[0] + b0[2] * 0.5, b0[1] + b0[3] * 0.5
    m.call("ui_scroll", x=px, y=py, dy=60)
    b1 = clip_node(p2)["bounds"]
    S.check("D154 gestures", "wheel.vertical", b1[1] < b0[1] - 20 and abs(b1[0] - b0[0]) < 0.5, f"wheel down 60 pt: the clip moved {b0[1] - b1[1]:.0f} pt up, {b1[0] - b0[0]:.1f} pt sideways")
    m.call("ui_scroll", x=px, y=py, dy=-60)
    m.call("ui_scroll", x=px, y=py, dy=30, shift=True)
    b2 = clip_node(p2)["bounds"]
    S.check("D154 gestures", "shift_wheel.horizontal", abs(b0[0] - b2[0] - 30) < 0.5 and abs(b2[1] - b0[1]) < 0.5, f"Shift+wheel 30: the clip moved {b0[0] - b2[0]:.1f} pt left, {b2[1] - b0[1]:.1f} pt down")
    m.call("ui_key", key="w")
    time.sleep(0.2)
    b0 = clip_node(p2)["bounds"]
    px = b0[0] + b0[2] * 0.5  # beat 12 under the pointer
    m.call("ui_scroll", x=px, y=py, dy=-80, cmd=True)
    b3 = clip_node(p2)["bounds"]
    k = b3[2] / b0[2]
    stay = b3[0] + b3[2] * 0.5 - px
    S.check("D154 gestures", "cmd_wheel.zoom_at_pointer", k > 1.5 and abs(stay) < 2, f"⌘+wheel: {k:.2f}× wider; beat 12 (under the pointer) moved {stay:.2f} pt")
    S.shot("gesture-cmd-wheel-zoom")
    m.call("ui_scroll", x=px, y=py, magnify=-0.3)
    b4 = clip_node(p2)["bounds"]
    stay = b4[0] + b4[2] * 0.5 - px
    S.check("D154 gestures", "pinch.zoom_at_pointer", b4[2] < b3[2] * 0.9 and abs(stay) < 2, f"pinch out: {b4[2] / b3[2]:.2f}× the width; beat 12 moved {stay:.2f} pt")
    alt0 = clip_node(p2)["bounds"]
    m.call("ui_scroll", x=px, y=py, dy=-40, alt=True)
    alt1 = clip_node(p2)["bounds"]
    S.data["alt_wheel_over_lanes"] = {"width_before": alt0[2], "width_after": alt1[2], "height_before": alt0[3], "height_after": alt1[3]}



def loop_and_export(S, tD, tB, tK, tP, cD):
    """D162 ⌘L loops the selection; D163 Export Audio range and rendered-track choices."""
    m = S.m
    for _ in range(10):  # the gesture section's extra tracks
        m.call("project_undo")
    time.sleep(0.3)

    def proj():
        return m.call("project_get")

    def tree():
        return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}

    def node(suffix, t=None):
        t = t or tree()
        return next((n for i, n in t.items() if i.endswith(suffix)), None)

    def loop():
        pj = proj()
        return (pj.get("loop_start", 0) / Q, pj.get("loop_end", 0) / Q, pj.get("loop_on", False))

    m.call("ui_click", x=200, y=860)
    m.call("ui_key", key="w")
    time.sleep(0.3)
    b = node(f".clip.{cD}")["bounds"]
    cc = next(c for tr in proj()["tracks"] for c in tr.get("clips", []) if c["id"] == cD)
    per_q = b[2] / (cc["length"] / Q)
    x0 = b[0] - (cc["start"] / Q) * per_q
    t = tree()
    yb = {tid: t[f"arrangement.track.{tid}.header"]["bounds"] for tid in (tD, tB, tK, tP)}

    def bx(beat):
        return x0 + beat * per_q + 0.5

    def body(tid):
        return yb[tid][1] + yb[tid][3] * 0.7

    def sel_range(b0, b1, t0, t1):
        m.call("ui_drag", **{"from": {"x": bx(b0 + 0.2), "y": body(t0)}, "to": {"x": bx(b1 - 0.2), "y": body(t1)}})
        time.sleep(0.2)

    # ---------------- D162
    l0 = loop()
    sel_range(2, 6, tD, tB)
    m.call("ui_key", key="l", cmd=True)
    time.sleep(0.3)
    l1 = loop()
    S.check("D162 ⌘L", "range.loops_exactly", l1 == (2.0, 6.0, True), f"⌘L on the time selection 2..6: loop {l1[0]:g}..{l1[1]:g} beats, on {l1[2]} (before: {l0})")
    S.shot("cmd-l-range")
    m.call("project_undo")
    time.sleep(0.3)
    S.check("D162 ⌘L", "range.one_undo_step", loop() == l0, f"one ⌘Z: loop back to {loop()}")
    m.call("project_redo")
    time.sleep(0.3)
    # the Perc clip 8..16 clicked by its title: the loop on exactly its span
    t = tree()
    p2n = [n for i, n in t.items() if i.startswith(f"arrangement.track.{tP}.clip.") and i.count(".") == 4]
    p2n = max(p2n, key=lambda n: n["bounds"][0])
    m.call("ui_click", x=p2n["bounds"][0] + 20, y=p2n["bounds"][1] + 5)
    m.call("ui_key", key="l", cmd=True)
    time.sleep(0.3)
    l2 = loop()
    S.check("D162 ⌘L", "clip.loops_its_span", l2 == (8.0, 16.0, True), f"⌘L on the selected Perc clip 8..16: loop {l2[0]:g}..{l2[1]:g}, on {l2[2]}")
    S.shot("cmd-l-clip")

    # ---------------- D163
    exp = os.path.join(S.scratch, "export")

    def wait_job(timeout=180):
        t0 = time.time()
        while time.time() - t0 < timeout:
            st = m.call("status_get")
            if not st.get("job"):
                return st
            time.sleep(0.05)
        raise RuntimeError("render did not finish")

    def dlg():
        t = tree()
        return t, (t.get("dialog.render") or {}).get("states", {})

    def export(label, clicks):
        d = os.path.join(exp, label)
        os.makedirs(d, exist_ok=True)
        if not tree().get("dialog.render"):
            m.call("ui_key", key="r", cmd=True, shift=True)
            time.sleep(0.2)
        for c in clicks:
            m.call("ui_click", id=".".join(c.split(".")[:3]))  # D168: open the chooser
            m.call("ui_click", id=c)
        m.call("dialog_answer", paths=[os.path.join(d, "UT.wav")])
        m.call("ui_click", id="dialog.render.export")
        wait_job()
        time.sleep(0.3)
        return d, sorted(f for f in os.listdir(d) if f.endswith(".wav"))

    m.call("ui_click", x=bx(2), y=body(tP) + 400)
    sel_range(2, 6, tD, tB)
    m.call("ui_key", key="r", cmd=True, shift=True)
    time.sleep(0.3)
    t, st = dlg()
    val = lambda i: (t.get(i) or {}).get("value")  # noqa: E731
    S.check("D163 export", "dialog.defaults", st.get("from") == "selection" and st.get("start_tick") == 2 * Q and st.get("length_tick") == 4 * Q and st.get("mode") == "main" and val("dialog.render.range") == "Time Selection" and val("dialog.render.mode") == "Main", f"opens on the selection 2..6 ({st.get('from')}, start {st.get('start_tick', 0) / Q:g}, length {st.get('length_tick', 0) / Q:g} beats); Rendered Track {val('dialog.render.mode')}, Render Range {val('dialog.render.range')}")
    S.shot("export-dialog")
    shutil.copy(os.path.join(S.out, "shots", S.shots[-1]), os.path.join(S.out, "d168", "after-1440x900.png"))
    m.call("ui_click", id="dialog.render.rate")
    t, _ = dlg()
    opts = sorted(i.split(".")[-1] for i in t if i.startswith("dialog.render.rate."))
    S.check("D168 dialog", "chooser.opens", (t.get("dialog.render.rate") or {}).get("states", {}).get("expanded") is True and len(opts) == 7, f"Sample Rate chooser open: {opts}")
    S.shot("export-dialog-chooser")
    shutil.copy(os.path.join(S.out, "shots", S.shots[-1]), os.path.join(S.out, "d168", "after-chooser-1440x900.png"))
    m.call("ui_key", key="escape")
    t, st = dlg()
    S.check("D168 dialog", "chooser.esc_closes_first", t.get("dialog.render") is not None and not (t.get("dialog.render.rate") or {}).get("states", {}).get("expanded"), "Esc closes the open chooser, the sheet stays")
    m.call("ui_click", id="dialog.render.range")
    m.call("ui_click", id="dialog.render.range.loop")
    _, st = dlg()
    ok_loop = st.get("start_tick") == 8 * Q and st.get("length_tick") == 8 * Q and st.get("from") == "loop"
    m.call("ui_click", id="dialog.render.range")
    m.call("ui_click", id="dialog.render.range.song")
    _, st = dlg()
    ok_song = st.get("start_tick") == 0 and st.get("length_tick") == 16 * Q and st.get("from") == "song"
    S.check("D163 export", "dialog.range_choice", ok_loop and ok_song, f"Loop → 8..16 ({ok_loop}); Whole Song → 0..16 ({ok_song})")
    m.call("ui_click", id="dialog.render.range")
    m.call("ui_click", id="dialog.render.range.selection")
    d, files = export("main", ["dialog.render.mode.main"])
    info, ch = read_wav(os.path.join(d, "UT.wav"))
    S.check("D163 export", "main.length_equals_selection", files == ["UT.wav"] and info["frames"] == 4 * FPB, f"{files}: {info['frames']} frames = {info['frames'] / FPB:g} beats (the selection is 4 beats)")
    main_sel = ch
    d, files = export("all", ["dialog.render.range.selection", "dialog.render.mode.all"])
    want = sorted(["UT Main.wav", "UT Drums.wav", "UT Bass.wav", "UT Keys.wav", "UT Perc.wav"])
    S.check("D163 export", "all.files", files == want, f"{files}")
    mn = read_wav(os.path.join(d, "UT Main.wav"))[1]
    parts = [read_wav(os.path.join(d, f))[1] for f in files if f != "UT Main.wav"]
    worst = max(abs(sum(p[c][i] for p in parts) - mn[c][i]) for c in range(2) for i in range(len(mn[c])))
    null_db = 20 * math.log10(worst) if worst > 0 else -math.inf
    lens = {f: read_wav(os.path.join(d, f))[0]["frames"] for f in files}
    S.check("D163 export", "all.tracks_sum_to_main", null_db < -90 and set(lens.values()) == {4 * FPB}, f"|Σ track files − Main| peak {fmt_db(null_db)} dBFS; every file {set(lens.values())} frames")
    S.check("D163 export", "all.main_equals_main_render", diff_db(mn[0], main_sel[0]) < -120, f"UT Main.wav vs the Main export: {fmt_db(diff_db(mn[0], main_sel[0]))} dBFS")
    d, files = export("selected", ["dialog.render.range.selection", "dialog.render.mode.selected"])
    S.check("D163 export", "selected.files", files == sorted(["UT Drums.wav", "UT Bass.wav"]), f"Selected Tracks Only (the selection's tracks): {files}")
    d, files = export("song", ["dialog.render.range.song", "dialog.render.mode.main"])
    info, _ = read_wav(os.path.join(d, "UT.wav"))
    S.check("D163 export", "song.length", info["frames"] == 16 * FPB, f"Whole Song: {info['frames'] / FPB:g} beats")
    S.shot("export-done")
    m.call("ui_key", key="escape")


def dialog_sizes(S, prefs):
    """D168: the Export Audio sheet at small windows (its own short launches), screenshots."""
    for size in ("800x500", "1024x640"):
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)
        S.proc, S.m, _ = launch_args(S.binary, S.home, ["--offscreen", "--prefs", prefs, "--size", size])
        m = S.m
        m.call("workspace_switch", name="arrange_session")
        time.sleep(0.4)
        m.call("ui_key", key="r", cmd=True, shift=True)
        time.sleep(0.3)
        tr = m.call("ui_get_tree")
        W, H = tr["window"]["w"], tr["window"]["h"]
        nodes = [n for n in tr["nodes"] if n["id"].startswith("dialog.render") and n["states"].get("visible")]
        out = [n["id"] for n in nodes if n["bounds"][0] < -1 or n["bounds"][1] < -1 or n["bounds"][0] + n["bounds"][2] > W + 1 or n["bounds"][1] + n["bounds"][3] > H + 1]
        cols = next((n["states"].get("columns") for n in nodes if n["id"] == "dialog.render"), None)
        S.check("D168 dialog", f"fits.{size}", nodes and not out, f"{W:g}x{H:g}: {len(nodes)} dialog nodes, {cols} column(s), outside the window: {out[:3]}")
        S.shot(f"export-dialog-{size}")
        shutil.copy(os.path.join(S.out, "shots", S.shots[-1]), os.path.join(S.out, "d168", f"after-{size}.png"))


if __name__ == "__main__":
    sys.exit(main())
