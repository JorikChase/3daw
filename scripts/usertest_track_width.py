#!/usr/bin/env python3
"""D155 user test: the track stereo Width control under Pan.

One 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: the window renders but is never
shown or activated),
driven over MCP like a user: the Width box sits right under Pan in the Arrange + Session headers
(D117), is dragged, undone, double-clicked back to 100 %; the sound is checked on offline renders
(0 % = mono, 200 % = side doubled, an automated sweep), the value survives save + reopen, and the
mixer strips carry it too. Never touches Ableton Live or the user's own 3DAW windows.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_track_width.py
Writes docs/tests/track-width/{report.md, results.json, shots/}.
"""
import math, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "track-width")
Q = 705600


def node(S, nid):
    for n in S.call("ui_get_tree")["nodes"]:
        if n["id"] == nid:
            return n
    return None


def width_of(S, tid):
    for t in S.call("project_get")["tracks"]:
        if t["id"] == tid:
            return t.get("width", 1)
    return None


def render(S, path, beats=4):
    S.call("render_offline", start=0, end=beats * Q, path=path)
    return read_wav(path)[1]


def side_mid(wav, a, b):
    """RMS of (L−R)/2 and (L+R)/2 over frames a..b."""
    ch = wav
    L, R = ch[0], ch[1]
    s = m = 0.0
    for i in range(a, b):
        s += ((L[i] - R[i]) / 2) ** 2
        m += ((L[i] + R[i]) / 2) ** 2
    n = max(1, b - a)
    return math.sqrt(s / n), math.sqrt(m / n)


def main():
    os.makedirs(OUT, exist_ok=True)
    with Session("track-width", OUT, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "Track Width under Pan (D155)",
        "An offscreen 3DAW driven over MCP: the Width box in the right-hand track headers (Arrange + "
        "Session, D117), dragged, undone, reset; renders checked for mono / wide / automated width; "
        "save + reopen; the mixer strip.",
        S.data.get("findings", []),
        notes=["Live's mixer has no stereo width, so Width is 3DAW-only: an .als export leaves it "
               "out and its report says so (unit test in src/io/als_write.zig).",
               "Width acts at the fader, with Pan (after the sends, which are tapped before the fader "
               "as Pan is); 100 % leaves the samples untouched (bit-exact, src/engine/tests.zig)."])


def run(S):
    sc = S.scratch
    S.call("workspace_switch", name="arrange_session")
    tid = S.call("track_add", name="Stereo")["created"]
    # a stereo clip whose sides differ (220 Hz left, 330 Hz right)
    sr = 48000
    wav = os.path.join(sc, "stereo.wav")
    write_wav(wav, [(0.4 * math.sin(2 * math.pi * 220 * i / sr), 0.4 * math.sin(2 * math.pi * 330 * i / sr)) for i in range(sr * 2)])
    media = S.call("media_import", path=wav)["media"]
    S.call("clip_add", track=tid, media=media, start=0, length=4 * Q, name="stereo")
    S.call("ui_click", id=f"arrangement.track.{tid}.header")
    S.flush()

    # ---- the box: right under Pan, same column and size
    pan = node(S, f"arrangement.track.{tid}.header.pan")
    wn = node(S, f"arrangement.track.{tid}.header.width")
    if not (pan and wn):
        S.check("layout", "width.node", False, "no pan / width node")
        return
    pb, wb = pan["bounds"], wn["bounds"]
    S.check("layout", "width.under_pan", abs(pb[0] - wb[0]) < 0.5 and abs(pb[2] - wb[2]) < 0.5 and 0 <= wb[1] - (pb[1] + pb[3]) <= 6,
            f"pan {pb}, width {wb}")
    S.check("layout", "width.visible_100", wn["states"].get("visible") and abs(wn["value"]["current"] - 1) < 1e-6 and wn["value"]["max"] == 2,
            f"{wn['states']} {wn['value']}")
    S.shot("width-under-pan-100")

    # ---- drag right: wider; one undo step back to 100 %
    cx, cy = wb[0] + wb[2] / 2, wb[1] + wb[3] / 2
    S.call("ui_drag", **{"from": {"x": cx, "y": cy}, "to": {"x": cx + 30, "y": cy}, "steps": 6})
    w1 = width_of(S, tid)
    S.check("drag", "drag.right.wider", w1 is not None and 1.2 <= w1 <= 2, f"width {w1}")
    S.shot("dragged-wider")
    S.call("project_undo")
    w2 = width_of(S, tid)
    S.check("drag", "undo.one.step", w2 == 1, f"after one undo: {w2}")
    S.call("ui_drag", **{"from": {"x": cx, "y": cy}, "to": {"x": cx - 200, "y": cy}, "steps": 6})
    w3 = width_of(S, tid)
    S.check("drag", "drag.left.mono.clamped", w3 == 0, f"width {w3}")
    S.shot("dragged-mono")
    S.call("ui_double_click", x=cx, y=cy)
    S.check("drag", "double_click.100", width_of(S, tid) == 1, f"width {width_of(S, tid)}")

    # ---- the sound (offline renders, real engine)
    a, b = 4800, 4800 + 24000
    S.call("track_set_width", track=tid, width=1.0)
    r1 = render(S, os.path.join(sc, "w100.wav"))
    S.call("track_set_width", track=tid, width=0.0)
    r0 = render(S, os.path.join(sc, "w0.wav"))
    S.call("track_set_width", track=tid, width=2.0)
    r2 = render(S, os.path.join(sc, "w200.wav"))
    s1, m1 = side_mid(r1, a, b)
    s0, m0 = side_mid(r0, a, b)
    s2, m2 = side_mid(r2, a, b)
    S.data["render_rms"] = {"100": [s1, m1], "0": [s0, m0], "200": [s2, m2]}
    S.check("sound", "w0.mono", s0 < 1e-5 and abs(m0 - m1) < 1e-4 * max(1, m1), f"side {s0:.6f}, mid {m0:.5f} (100 %: {m1:.5f})")
    S.check("sound", "w200.side_doubled", abs(s2 / s1 - 2) < 0.01 and abs(m2 - m1) < 1e-4, f"side {s2:.5f} vs {s1:.5f}, mid {m2:.5f}")
    # automated 0 % → 200 % over the first two beats: mono at the start, wide at the end
    S.call("track_set_width", track=tid, width=1.0)
    lane = S.call("auto_lane_add", track=tid, addr={"owner": tid, "param": 2})["created"]
    S.call("auto_point_add", lane=lane, tick=0, value=0.0)
    S.call("auto_point_add", lane=lane, tick=2 * Q, value=1.0)
    ra = render(S, os.path.join(sc, "wauto.wav"))
    sa0, _ = side_mid(ra, 100, 300)
    sa1, _ = side_mid(ra, 2 * 24000, 3 * 24000)
    S.check("sound", "automated.sweep", sa0 < 0.02 * s1 and abs(sa1 / s1 - 2) < 0.02, f"side at start {sa0:.5f}, after 2 beats {sa1:.5f} (100 %: {s1:.5f})")
    S.shot("automated-width-lane")

    # ---- save + reopen keeps the width
    S.call("auto_lane_remove", lane=lane)
    S.call("track_set_width", track=tid, width=1.5)
    song = os.path.join(sc, "Width.3daw")
    S.call("project_save", path=song)
    S.call("track_set_width", track=tid, width=1.0)
    S.call("project_open", path=song)
    S.flush()
    S.check("project", "save.reopen", width_of(S, tid) == 1.5, f"width after reopen {width_of(S, tid)}")
    wn = node(S, f"arrangement.track.{tid}.header.width")
    S.check("project", "header.shows.150", wn and abs(wn["value"]["current"] - 1.5) < 1e-6, f"{wn and wn['value']}")
    S.shot("reopened-150")

    # ---- the mixer strip has it too
    S.call("workspace_switch", name="edit_mix")
    S.call("ui_key", key="=", cmd=True)  # Edit + Mix: ⌘= swaps the main area to the mixer
    S.flush()
    mw = node(S, f"mixer.track.{tid}.width")
    if not mw:
        S.data["mixer_ids"] = [n["id"] for n in S.call("ui_get_tree")["nodes"] if n["id"].startswith("mixer")][:40]
    S.check("mixer", "mixer.width", bool(mw) and abs(mw["value"]["current"] - 1.5) < 1e-6, f"{mw and mw['value']}")
    S.shot("mixer-strip-width")
    S.call("workspace_switch", name="arrange_session")


if __name__ == "__main__":
    sys.exit(main())
