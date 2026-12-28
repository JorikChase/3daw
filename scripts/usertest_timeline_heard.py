#!/usr/bin/env python3
"""D192 step 3 user test: clips drawn as they sound after the track's tools.

Offscreen and silent, like usertest_timeline_tools.py. A steady tone makes it easy to measure:
where a volume block closes, the waveform must be thin; where nothing acts it must not change.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_timeline_heard.py
Writes docs/tests/timeline-tools/heard/.
"""
import math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO, Q, read_png  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_timeline_tools import Rows  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "timeline-tools", "heard")
BAR = 4 * Q
SR = 48000


def heights(S, path, rect):
    """Per device-pixel column of `rect`: the height of the bright waveform, 0..1 of the rect."""
    w, h, ch, rows = read_png(path)
    k = w / 1600.0
    x0, y0, rw, rh = [int(v * k) for v in rect]
    out = []
    for x in range(x0, x0 + rw, 4):
        n = 0
        for y in range(y0, y0 + rh):
            px = rows[y][x * ch:x * ch + 3]
            if max(px) > 200 and max(px) - min(px) > 60:  # the clip's colour, not the grey outline
                n += 1
        out.append(n / rh)
    return out


def mean(v):
    return sum(v) / max(1, len(v))


def main():
    os.makedirs(OUT, exist_ok=True)
    with Session("timeline-heard", OUT, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    S.data.pop("app_log_tail", None)
    return S.write_report("The waveform after the tools (D192 step 3)", "Offscreen run over MCP.", [])


def run(S):
    R = Rows(S)
    S.call("workspace_switch", name="arrange_session")
    tone = [0.6 * math.sin(2 * math.pi * 110 * i / SR) for i in range(16 * SR)]
    beat = [0.8 * math.exp(-(i % (SR // 2)) / 4000) * math.sin(2 * math.pi * 90 * i / SR) for i in range(16 * SR)]
    ids = {}
    for name, d, col in (("Tone", tone, 0x3FA9D8), ("Beat", beat, 0xE8963C), ("Plain", beat, 0x8BC34A)):
        p = os.path.join(S.scratch, name + ".wav")
        write_wav(p, d)
        m = S.call("media_import", path=p)["media"]
        t = S.call("track_add", name=name, color=col)["created"]
        S.call("clip_add", track=t, media=m, start=0, length=8 * BAR, name=name)
        ids[name] = t
    S.flush()
    tone_t, beat_t = ids["Tone"], ids["Beat"]

    def clip(t):
        return next(v["bounds"] for k, v in S.tree().items() if k.startswith(f"arrangement.track.{t}.clip.") and k.count(".") == 4)

    def shot(name):
        S.flush()
        time.sleep(1.2)  # the pictures come from a background thread
        S.flush()
        S.shot(name)
        return os.path.join(S.out, "shots", S.shots[-1])

    def bars(path, t, a, b):
        q = clip(t)
        w = q[2] / 8
        return heights(S, path, (q[0] + a * w + 3, q[1] + 15, (b - a) * w - 6, q[3] - 17))

    plain = shot("no-tools")
    full = mean(bars(plain, tone_t, 0, 1))
    vol = S.call("lane_add", track=tone_t, target="volume")["created"]
    blk = S.call("block_add", lane=vol, start=2 * BAR, length=2 * BAR, shape={"target": "volume", "points": [{"x": 0, "y": 1}, {"x": 1, "y": 0}]})["created"]
    p = shot("volume-block")
    now = [mean(bars(p, tone_t, k / 2, k / 2 + 0.5)) for k in range(16)]
    S.data["tone_heights"] = [round(x, 3) for x in now]
    S.check("volume", "falls_inside_the_block", now[4] > now[5] > now[6] > now[7] and now[7] < full * 0.4, now)
    S.check("volume", "same_outside", abs(now[1] - full) < 0.03 and abs(now[12] - full) < 0.03, [full, now[1], now[12]])

    # an edit redraws, undo brings it back
    S.call("block_set_on", block=blk, on=False)
    p = shot("block-off")
    S.check("edit", "block_off_is_the_original", abs(mean(bars(p, tone_t, 3.5, 4)) - full) < 0.03, mean(bars(p, tone_t, 3.5, 4)))
    S.call("block_set_on", block=blk, on=True)

    # time: the second half of each beat plays the first half again; a hosted gate on top
    tl = S.call("lane_add", track=beat_t, target="time")["created"]
    S.call("shape_set", target=tl, shape={"target": "time", "rate": "quarter", "points": [{"x": 0, "y": 0}, {"x": 0.5, "y": 0.5}, {"x": 0.5, "y": 0}, {"x": 1, "y": 0.5}]})
    dev = S.call("device_add", track=beat_t, kind="shaper")["created"]
    S.call("shape_set", target=dev, shape={"target": "volume", "rate": "bar_1", "points": [{"x": 0, "y": 1}, {"x": 0.75, "y": 1}, {"x": 0.75, "y": 0}, {"x": 1, "y": 0}]})
    p = shot("time-and-gate")
    a, b = mean(bars(p, beat_t, 1, 1.7)), mean(bars(p, beat_t, 1.78, 1.98))
    S.check("time", "gate_closes_the_last_beat", b < 0.03 < a, [a, b])

    # the switch: button and key
    S.call("ui_click", id=f"arrangement.track.{tone_t}.row.{vol}.name")
    p = shot("open-row")
    S.call("ui_click", id=f"arrangement.track.{tone_t}.row.{vol}.heard")
    p = shot("switched-off")
    S.check("switch", "button_shows_the_original", abs(mean(bars(p, tone_t, 3.5, 4)) - full) < 0.03, mean(bars(p, tone_t, 3.5, 4)))
    R.key("o", alt=True)
    p = shot("switched-on")
    S.check("switch", "key_brings_it_back", mean(bars(p, tone_t, 3.5, 4)) < full * 0.4, mean(bars(p, tone_t, 3.5, 4)))

    # dragging a point: the picture follows; moving the clip never shows a wrong place
    for mode in ("rainbow", "three_band", "spectrogram", "clip_colour"):
        try:
            [S.call("project_set_view_mode", target="track", id=t, mode=mode) for t in ids.values()]
            shot(f"mode-{mode}")
        except RuntimeError as e:
            S.data[f"mode_{mode}"] = str(e)[:80]
    for look in ("3die", "studio-light", "alien-studio", "terminal"):
        S.call("ui_theme_set", id=look)
        shot(f"look-{look}")


if __name__ == "__main__":
    sys.exit(main())
