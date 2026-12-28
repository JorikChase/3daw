#!/usr/bin/env python3
"""D192 step 4 user test: rows of blocks for the parameters of the mixer, EQ and other devices,
and the tool's (and a block's own) settings in the open row.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_timeline_params.py
Writes docs/tests/timeline-tools/params/. Offscreen and silent, like usertest_timeline_tools.py.
"""
import math, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402
from usertest_timeline_tools import Rows, rms  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "timeline-tools", "params")
BAR = 4 * Q
SR = 48000


def main():
    os.makedirs(OUT, exist_ok=True)
    with Session("timeline-params", OUT, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    S.data.pop("app_log_tail", None)
    return S.write_report("Rows for every parameter (D192 step 4)", "Offscreen run over MCP.", [])


def run(S):
    R = Rows(S)
    S.call("workspace_switch", name="arrange_session")
    tone = [0.4 * math.sin(2 * math.pi * 220 * i / SR) + 0.2 * math.sin(2 * math.pi * 3000 * i / SR) for i in range(16 * SR)]
    p = os.path.join(S.scratch, "tone.wav")
    write_wav(p, tone)
    m = S.call("media_import", path=p)["media"]
    ids = [S.call("track_add", name=n, color=c)["created"] for n, c in (("Tone", 0x3FA9D8), ("Keys", 0xE8963C))]
    for t in ids:
        S.call("clip_add", track=t, media=m, start=0, length=8 * BAR, name="Tone")
    t = ids[0]
    eq = S.call("device_add", track=t, kind="eq")["created"]
    S.call("eq_set_band", device=eq, band=1, value={"on": True, "freq_hz": 1000, "gain_db": 9, "q": 1})
    S.call("device_add", track=t, kind="compressor")
    S.flush()
    trk = lambda: next(x for x in S.call("project_get")["tracks"] if x["id"] == t)
    base = f"arrangement.track.{t}"

    # the control moved last is offered first
    r = S.tree()
    gain = next((k for k in r if k.startswith(f"mixer.") and k.endswith(f".{t}.gain")), None) or next((k for k in r if str(t) in k and "gain" in k), None)
    S.data["gain_control"] = gain
    S.call("ui_click", id=base)
    if gain:
        b = r[gain]["bounds"]
        R.drag((b[0] + b[2] / 2, b[1] + b[3] / 2), (b[0] + b[2] / 2 + 6, b[1] + b[3] / 2 - 4))
    R.key("p", alt=True)
    items = {k: v for k, v in S.tree().items() if k.startswith("automation.picker.item.")}
    names = [items[k]["name"] for k in sorted(items, key=lambda k: int(k.split(".")[-1]))]
    S.data["picker"] = names
    S.shot("picker")
    S.check("picker", "opens_with_the_tracks_parameters", "Volume" in names and "Threshold" in names, names[:12])
    S.check("picker", "last_touched_first", gain is None or names[:1] == ["Last touched"] or "Track volume" in names[:2], names[:3])
    vol = next(k for k, v in items.items() if v["name"] == "Volume")
    S.call("ui_click", id=vol)
    S.flush()
    lane = trk()["auto_lanes"][0]["id"]
    row = f"{base}.row.{lane}"
    S.check("row", "opens", S.tree()[row]["value"]["open"], S.tree()[row]["value"])
    S.shot("empty-row")

    L = S.tree()[row]["bounds"]
    clip = next(v["bounds"] for k, v in S.tree().items() if k.startswith(f"{base}.clip.") and k.count(".") == 4)
    X = lambda bar: clip[0] + clip[2] / 8 * bar
    S.call("track_set_mute", track=ids[1], on=True)  # only the edited track is measured
    ref = os.path.join(S.scratch, "a.wav")
    S.call("render_offline", path=ref, start=0, end=8 * BAR)
    R.drag((X(2) + 3, L[1] - 10), (X(4) - 3, L[1] - 10))
    b = R.blocks(lane)
    S.check("block", "drawn_flat_at_the_present_value", len(b) == 1 and b[0]["start"] == 2 * BAR and b[0]["length"] == 2 * BAR and b[0]["shape"]["points"][0]["y"] == b[0]["shape"]["points"][1]["y"], b)
    out = os.path.join(S.scratch, "b.wav")
    S.call("render_offline", path=out, start=0, end=8 * BAR)
    A, B = read_wav(ref)[1][0], read_wav(out)[1][0]
    k = len(A) // 8
    S.check("sound", "a_new_block_changes_nothing", max(abs(x - y) for x, y in zip(A, B)) < 2e-3, max(abs(x - y) for x, y in zip(A, B)))
    S.call("ui_click", id=f"{row}.block.{b[0]['id']}.point.1")
    S.call("ui_click", id=f"{row}.value")
    S.call("ui_type", text="-30")
    R.key("enter")
    S.shot("typed-value")
    S.call("render_offline", path=out, start=0, end=8 * BAR)
    B = read_wav(out)[1][0]
    S.data["last_quarter_bar_db"] = 20 * math.log10(rms(B, int(3.8 * k), int(3.95 * k)) / rms(A, int(3.8 * k), int(3.95 * k)))
    S.check("sound", "falls_in_the_block_only", S.data["last_quarter_bar_db"] < -15 and abs(rms(B, 0, k) - rms(A, 0, k)) < 1e-4 and abs(rms(B, 5 * k, 6 * k) - rms(A, 5 * k, 6 * k)) < 1e-4, S.data["last_quarter_bar_db"])
    R.key("z", cmd=True)
    S.check("undo", "typing_is_one_step", R.blocks(lane)[0]["shape"]["points"][1]["y"] == b[0]["shape"]["points"][1]["y"], R.blocks(lane))

    # an LFO on the EQ's second band
    S.call("ui_click", id=f"{base}.rows.add")
    items = {k: v for k, v in S.tree().items() if k.startswith("automation.picker.item.")}
    f = next((k for k, v in items.items() if v["name"] == "EQ 2 Frequency"), None)
    S.check("picker", "plus_button_opens_it", f is not None, [v["name"] for v in items.values()][:20])
    S.call("ui_click", id=f)
    S.flush()
    fl = trk()["auto_lanes"][1]["id"]
    frow = f"{base}.row.{fl}"
    L = S.tree()[frow]["bounds"]
    R.drag((X(1) + 3, L[1] - 10), (X(5) - 3, L[1] - 10))
    S.call("ui_click", id=f"{frow}.tool.1")
    S.check("source", "lfo_on_a_parameter", R.blocks(fl)[0]["shape"].get("src") == "lfo", R.blocks(fl)[0]["shape"])
    S.shot("eq-lfo")
    S.call("ui_click", id=f"{frow}.over")
    S.shot("eq-over-audio")
    S.call("ui_click", id=f"{frow}.over")

    # a tool's settings and a block's own
    sh = S.call("lane_add", track=t, target="pitch")["created"]
    S.call("block_add", lane=sh, start=BAR, length=2 * BAR)
    S.flush()
    prow = f"{base}.row.{sh}"
    S.call("ui_click", id=f"{prow}.name")
    S.call("ui_click", id=f"{prow}.block.{R.blocks(sh)[0]['id']}")
    S.call("ui_click", id=f"{prow}.tool.5")
    S.shot("settings")
    S.call("ui_click", id=f"{prow}.tool.60")
    S.check("settings", "own", R.blocks(sh)[0].get("own") is True, R.blocks(sh)[0])
    S.shot("settings-own")
    S.call("ui_click", id=f"{prow}.tool.5")
    # a long song: a row opened low in the arrangement scrolls into view, with its curve bar
    many = [S.call("track_add", name=f"Track {i + 3}", color=0x7E57C2)["created"] for i in range(15)]
    lanes = [S.call("lane_add", track=x, target="volume")["created"] for x in many]
    S.flush()
    n = S.tree()
    end = min(v["bounds"][1] for k, v in n.items() if k.startswith("arrangement.track.") and k.count(".") == 2 and v.get("name") == "Main")
    low = max((x for x in zip(many, lanes) if f"arrangement.track.{x[0]}.row.{x[1]}.name" in n and n[f"arrangement.track.{x[0]}.row.{x[1]}.name"].get("visible") is not False and n[f"arrangement.track.{x[0]}.row.{x[1]}.name"]["bounds"][1] < end - 20), key=lambda x: n[f"arrangement.track.{x[0]}.row.{x[1]}.name"]["bounds"][1], default=None)
    S.check("scroll", "a_low_row_exists", low is not None, end)
    lrow = f"arrangement.track.{low[0]}.row.{low[1]}"
    y0 = n[f"{lrow}.name"]["bounds"][1]
    S.call("ui_click", id=f"{lrow}.name")
    S.flush()
    q = S.tree()[f"{lrow}.tool.1"]["bounds"]
    S.check("scroll", "open_row_and_bar_are_seen", q[1] + q[3] <= end, [y0, q, end])
    S.shot("low-row-opened")
    y1 = S.tree()[f"{lrow}.name"]["bounds"][1]
    S.call("ui_click", id=f"{lrow}.name")
    S.call("ui_click", id=f"{lrow}.name")
    S.check("scroll", "no_move_when_it_fits", S.tree()[f"{lrow}.name"]["bounds"][1] == y1, y1)
    S.call("ui_click", id=f"{lrow}.name")
    for x in many:
        S.call("track_remove", track=x)
    S.flush()
    for look in ("3die-paper", "alien-studio", "studio-light", "terminal", "classic"):
        S.call("ui_theme_set", id=look)
        S.call("ui_click", id=f"{frow}.name")
        if not S.tree()[frow]["value"]["open"]:
            S.call("ui_click", id=f"{frow}.name")
        S.shot(f"look-{look}")


if __name__ == "__main__":
    sys.exit(main())
