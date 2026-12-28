#!/usr/bin/env python3
"""D192 step 5 user test: the handle on a selected range of audio.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_timeline_handle.py
Writes docs/tests/timeline-tools/handle/. Offscreen and silent, like usertest_timeline_tools.py.
"""
import math, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402
from usertest_timeline_tools import Rows, rms  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "timeline-tools", "handle")
BAR = 4 * Q
SR = 48000


def main():
    os.makedirs(OUT, exist_ok=True)
    with Session("timeline-handle", OUT, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    S.data.pop("app_log_tail", None)
    return S.write_report("The handle on selected audio (D192 step 5)", "Offscreen run over MCP.", [])


def run(S):
    R = Rows(S)
    S.call("workspace_switch", name="arrange_session")
    beat = [0.6 * math.exp(-(i % (SR // 2)) / 6000) * math.sin(2 * math.pi * 200 * i / SR) for i in range(16 * SR)]
    p = os.path.join(S.scratch, "beat.wav")
    write_wav(p, beat)
    m = S.call("media_import", path=p)["media"]
    ids = [S.call("track_add", name=n, color=c)["created"] for n, c in (("Beat", 0x3FA9D8), ("Keys", 0xE8963C))]
    for t in ids:
        S.call("clip_add", track=t, media=m, start=0, length=8 * BAR, name="Beat")
    S.flush()
    t = ids[0]
    base = f"arrangement.track.{t}"
    clip = lambda: next(v["bounds"] for k, v in S.tree().items() if k.startswith(f"{base}.clip.") and k.count(".") == 4)
    c = clip()
    X = lambda bar: c[0] + c[2] / 8 * bar
    handle = lambda: S.tree().get(f"{base}.handle")
    text = lambda: handle()["value"]["text"]
    trk = lambda: next(x for x in S.call("project_get")["tracks"] if x["id"] == t)
    S.call("track_set_mute", track=ids[1], on=True)  # only the edited track is measured
    ref = os.path.join(S.scratch, "a.wav")
    out = os.path.join(S.scratch, "b.wav")
    S.call("render_offline", start=0, end=8 * BAR, path=ref)
    A = read_wav(ref)[1][0]
    k = len(A) // 8

    def select(a, b):
        R.drag((X(a) + 2, c[1] + c[3] / 2), (X(b) - 2, c[1] + c[3] / 2))
        S.flush()

    def pull(dy):
        q = handle()["bounds"]
        R.drag((q[0] + 30, q[1] + 9), (q[0] + 30, q[1] + 9 + dy))
        S.flush()

    def pick(name):
        S.call("ui_click", id=f"{base}.handle.tool")
        items = {v["name"]: i for i, v in S.tree().items() if i.startswith("automation.picker.item.")}
        S.call("ui_click", id=items[name])
        return list(items)

    S.check("handle", "none_without_a_selection", handle() is None, handle())
    select(2, 4)
    S.check("handle", "shows_on_the_selection", handle() is not None, S.tree().get("arrangement.selection"))
    S.shot("handle")
    before = S.call("project_get")["tracks"]
    pull(60)
    b = trk()["blocks"]
    S.check("volume", "one_block_on_the_range", len(b) == 1 and b[0]["start"] == 2 * BAR and b[0]["length"] == 2 * BAR, b)
    S.data["volume_text"] = text()
    S.shot("volume")
    S.call("render_offline", start=0, end=8 * BAR, path=out)
    B = read_wav(out)[1][0]
    got = 20 * math.log10(rms(B, 2 * k + 500, 4 * k - 500) / rms(A, 2 * k + 500, 4 * k - 500))
    S.check("volume", "sounds_as_it_reads", abs(got - float(text().split()[0])) < 0.15, [got, text()])
    S.check("volume", "same_outside", B[:2 * k] == A[:2 * k] and B[4 * k + 500:] == A[4 * k + 500:], "")
    R.key("z", cmd=True)
    S.check("volume", "one_undo_step", S.call("project_get")["tracks"] == before, len(trk()["lanes"]))
    R.key("z", cmd=True, shift=True)
    select(5, 6)
    names = pick("Pitch")
    S.data["menu"] = names
    pull(-40)
    S.data["pitch_text"] = text()
    S.check("pitch", "whole_semitones", text().startswith("+") and "." not in text(), text())
    S.shot("pitch")
    select(6, 7)
    S.call("ui_click", id=f"{base}.handle.tool")
    S.shot("menu")
    R.key("escape")
    pick("Time")
    pull(-50)
    S.data["time_text"] = text()
    S.check("time", "repeats", text().startswith("Repeat"), text())
    S.shot("time")
    S.call("render_offline", start=0, end=8 * BAR, path=out)
    B = read_wav(out)[1][0]
    n = int(text().split()[1])
    w = k // n
    d = max(abs(B[6 * k + 300 + i] - B[6 * k + w + 300 + i]) for i in range(0, w - 600, 7))
    S.check("time", "the_same_sound_again", d < 0.01, d)
    R.key("down", alt=True)
    S.check("keys", "option_down_is_one_step_back", int(text().split()[1]) < n, text())
    # small tracks and other looks
    for look in ("3die-paper", "alien-studio", "studio-light", "terminal"):
        try:
            S.call("ui_theme_set", id=look)
            S.shot(f"look-{look}")
        except RuntimeError as e:
            S.data[f"look_{look}"] = str(e)[:80]


if __name__ == "__main__":
    sys.exit(main())
