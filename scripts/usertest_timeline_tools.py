#!/usr/bin/env python3
"""D192 user test: tools as rows of blocks under each track.

One 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: it renders but is never shown),
driven over MCP with mouse and keyboard events like a person would, on a synthetic song. Checks the
edits in the project, one undo step per action and the sound on offline renders; one screenshot per
step, then every look.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_timeline_tools.py
Writes docs/tests/timeline-tools/{results.json, shots/} and results.md (report.md is by hand).
"""
import json, math, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO, Q  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402
from usertest_render import read_wav  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "timeline-tools")
BAR = 4 * Q


class Rows:
    def __init__(self, S):
        self.S = S

    def key(self, k, **mods):
        self.S.call("ui_key", key=k, **mods)

    def nodes(self):
        return self.S.tree()

    def bounds(self, nid):
        return self.nodes()[nid]["bounds"]

    def blocks(self, lane=None):
        out = []
        for t in self.S.call("project_get")["tracks"]:
            for b in t.get("blocks", []):
                if lane is None or b["lane"] == lane:
                    out.append(b)
        return sorted(out, key=lambda b: b["start"])

    def drag(self, a, b, **mods):
        self.S.call("ui_drag", **{"from": {"x": a[0], "y": a[1]}, "to": {"x": b[0], "y": b[1]}, "steps": 6, "modifiers": mods})


def rms(ch, a, b):
    return math.sqrt(sum(x * x for x in ch[a:b]) / max(1, b - a))


def main():
    os.makedirs(OUT, exist_ok=True)
    keep = os.path.join(OUT, "report.md")
    old = open(keep).read() if os.path.exists(keep) else None
    with Session("timeline-tools", OUT, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    S.data.pop("app_log_tail", None)  # holds local paths
    r = S.write_report("Tools as rows of blocks (D192)", "Offscreen run over MCP.", [])
    os.replace(keep, os.path.join(OUT, "results.md"))
    if old is not None:
        open(keep, "w").write(old)
    return r


def curve_bar(S, R, base, vol, pitch, X, ppb):
    """D198: sources, presets, splines and several points at once, in the open row."""
    row = f"{base}.{vol}"
    tool = lambda i: f"{row}.tool.{i}"
    blk = R.blocks(vol)[0]
    if '"open":false' in str(R.nodes()[row]["value"]).replace(" ", ""):
        S.call("ui_click", id=f"{row}.name")
    S.call("ui_click", id=f"{row}.block.{blk['id']}")
    shape = lambda: next(b for b in R.blocks(vol) if b["id"] == blk["id"])["shape"]
    ids = R.nodes()
    S.check("curve bar", "shows_for_the_selected_block", tool(1) in ids, [k for k in ids if ".tool." in k][:5])
    S.shot("curve-bar")
    old = shape()
    q = ids[tool(1)]["bounds"]
    S.call("ui_hover", x=q[0] + q[2] / 2, y=q[1] + q[3] / 2)
    S.check("curve bar", "hover_previews_only", shape() == old, "")
    S.shot("curve-lfo-hover")
    S.call("ui_click", id=tool(1))
    S.check("curve bar", "lfo", shape().get("src") == "lfo", shape())
    S.shot("curve-lfo")
    S.call("ui_click", id=tool(8 + 1))
    S.check("curve bar", "triangle", shape().get("wave") == "triangle" and len(shape()["points"]) == 3, shape())
    q = R.bounds(tool(16))
    R.drag((q[0] + 15, q[1] + 8), (q[0] + 35, q[1] + 8))
    S.check("curve bar", "slider_moves_the_peak", shape()["points"][1]["x"] > 0.6, shape()["points"][1])
    R.key("z", cmd=True)
    S.check("curve bar", "one_undo_step", abs(shape()["points"][1]["x"] - 0.5) < 1e-4, shape()["points"][1])
    S.call("ui_click", id=tool(2))
    S.shot("curve-envelope")
    S.call("ui_click", id=tool(3))
    S.shot("curve-random")
    # presets
    S.call("ui_click", id=tool(4))
    S.call("ui_click", id=tool(49))
    S.shot("curve-presets")
    n = R.nodes()
    pump = next((k for k, v in n.items() if k.startswith(f"{row}.tool.") and v.get("name") == "Pump"), None)
    S.check("presets", "pump_is_listed", pump is not None, [v.get("name") for k, v in n.items() if ".tool." in k])
    S.call("ui_click", id=pump)
    S.check("presets", "applied", len(shape()["points"]) == 3 and shape()["points"][0]["y"] == 0, shape()["points"])
    S.call("ui_click", id=tool(56))
    S.check("presets", "saved_as_own", tool(128) in R.nodes(), "")
    S.shot("curve-saved")
    # a box over the second half, then a source inside it
    body = R.bounds(row)
    a = blk["start"] / BAR
    loop = blk["loop"] / BAR
    R.drag((X(a + loop / 2) + 1, body[1] + 2), (X(a + loop) - 1, body[1] + body[3] - 2), shift=True)
    S.shot("curve-span")
    S.call("ui_click", id=tool(1))
    pts = shape()["points"]
    S.check("span", "lfo_inside_the_span_only", len(pts) > 5 and all(p["x"] >= 0.499 for p in pts[-5:]), pts)
    S.shot("curve-span-lfo")
    # several points: smooth, scale, flip, simplify
    R.key("escape")
    S.call("ui_click", id=f"{row}.block.{blk['id']}")
    S.call("block_set_shape", block=blk["id"], shape={"target": "volume", "points": [{"x": i / 8, "y": 0.2 + 0.6 * (i % 2)} for i in range(9)]})
    R.key("a", cmd=True)
    R.key("6")
    S.check("points", "six_makes_all_smooth", all(p.get("seg") == "smooth" for p in shape()["points"][1:]), shape()["points"])
    S.shot("curve-spline")
    R.key("5")
    S.shot("curve-hold")
    R.key("6")
    R.key("escape")
    S.call("ui_click", id=f"{row}.block.{blk['id']}.point.3")
    S.shot("curve-tangent")
    R.key("a", cmd=True)
    R.key("c", cmd=True)
    S.call("ui_click", id=f"{base}.{pitch}.name")
    R.key("v", cmd=True)
    ps = next(l for t in S.call("project_get")["tracks"] for l in t["lanes"] if l["id"] == pitch)["shape"]
    S.check("copy", "to_the_pitch_tool", len(ps["points"]) == 9, len(ps["points"]))
    S.shot("curve-pasted-pitch")
    R.key("z", cmd=True)
    S.call("ui_click", id=f"{row}.name")
    # sound: the spline as it is drawn
    S.flush()
    S.call("curve_edit", target=blk["id"], op="keyframes")
    S.call("curve_edit", target=blk["id"], op="simplify", tolerance=0.02)
    S.check("mcp", "curve_edit", len(shape()["points"]) >= 2, len(shape()["points"]))
    n = R.nodes()
    if tool(48) in n:
        S.call("ui_click", id=tool(4))


def run(S):
    R = Rows(S)
    S.call("workspace_switch", name="arrange_session")
    ids = {}
    for name, kind, col in [("Lead", "vox", 0xE0609A), ("Bass", "bass", 0x3FA7D6), ("Drums", "kick", 0xE8963A)]:
        path = os.path.join(S.scratch, kind + ".wav")
        write_wav(path, synth(kind, seconds=16.0, bpm=120))
        media = S.call("media_import", path=path)["media"]
        t = S.call("track_add", name=name, color=col)["created"]
        ids[name] = (t, media)
        S.call("clip_add", track=t, media=media, start=0, length=8 * BAR, name=name)
    lead = ids["Lead"][0]
    # a shaper device with hosted modules, and lanes on the track
    dev = S.call("device_add", track=lead, kind="shaper")["created"]
    pitch = S.call("shaper_module_add", device=dev, target="pitch")["created"]
    vol = S.call("lane_add", track=lead, target="volume")["created"]
    S.call("shape_set", target=dev, shape={"target": "volume", "rate": "quarter", "points": [{"x": 0, "y": 0.1}, {"x": 0.5, "y": 1, "bend": 0.4}, {"x": 1, "y": 1}]})
    S.call("shape_set", target=pitch, shape={"target": "pitch", "rate": "bar_1", "points": [{"x": 0, "y": 0.5}, {"x": 0.6, "y": 0.5}, {"x": 1, "y": 0.9}]})
    S.flush()
    base = f"arrangement.track.{lead}.row"
    n = R.nodes()
    S.check("rows", "hosted_and_lanes_have_rows", all(f"{base}.{x}" in n for x in (dev, pitch, vol)), [k for k in n if ".row." in k][:8])
    S.shot("ribbons")

    # ---- open, draw
    S.call("ui_click", id=f"{base}.{vol}.name")
    n = R.nodes()
    S.check("rows", "click_opens", '"open":true' in json.dumps(n[f"{base}.{vol}"]["value"]).replace(" ", "").replace("\\", ""), n[f"{base}.{vol}"]["value"])
    body = n[f"{base}.{vol}"]["bounds"]
    tr = n[f"arrangement.track.{lead}"]["bounds"] if f"arrangement.track.{lead}" in n else body
    clip = next(v["bounds"] for k, v in n.items() if k.startswith(f"arrangement.track.{lead}.clip.") and k.count(".") == 4)
    ppb = clip[2] / 8  # points per bar (the clip is 8 bars, all in view after the zoom below)
    x0 = clip[0]
    S.data["points_per_bar"] = ppb
    X = lambda bar: x0 + bar * ppb
    strip_y = body[1] - 12
    R.drag((X(1) + 3, strip_y), (X(3) - 3, strip_y))
    b = R.blocks(vol)
    S.check("draw", "block_over_bars_2_3", len(b) == 1 and b[0]["start"] == BAR and b[0]["length"] == 2 * BAR, b)
    S.shot("block-drawn")
    R.drag((X(2), strip_y), (X(4) + 2, strip_y))
    b = R.blocks(vol)
    S.check("move", "snaps_two_bars_on", b and b[0]["start"] == 3 * BAR, b)
    R.key("z", cmd=True)
    b = R.blocks(vol)
    S.check("move", "one_undo_step", b and b[0]["start"] == BAR, b)
    R.drag((X(2), strip_y), (X(5) + 1, strip_y), alt=True)
    b = R.blocks(vol)
    S.check("copy", "option_drag_copies", len(b) == 2 and b[1]["start"] == 4 * BAR, b)
    S.shot("block-copied")
    R.key("e", cmd=True)
    S.check("split", "cmd_e", len(R.blocks(vol)) == 3, len(R.blocks(vol)))
    R.key("d", cmd=True)
    S.check("duplicate", "cmd_d", len(R.blocks(vol)) >= 3, len(R.blocks(vol)))
    S.shot("split-and-duplicate")
    for _ in range(2):
        R.key("z", cmd=True)
    S.check("undo", "back_to_two_blocks", len(R.blocks(vol)) == 2, len(R.blocks(vol)))

    # ---- points and typed values
    first = R.blocks(vol)[0]["id"]
    S.call("ui_click", x=X(1) + ppb / 2, y=body[1] + body[3] * 0.4)
    n = R.nodes()
    pts = [k for k in n if k.startswith(f"{base}.{vol}.block.{first}.point.")]
    S.check("points", "click_adds", len(pts) >= 3, pts)
    R.key("enter")
    S.call("ui_type", text="-6")
    R.key("enter")
    ro = str(R.nodes()[f"{base}.{vol}"]["value"])
    S.check("points", "typed_-6_dB_reads_back", "-6.0 dB" in ro, ro[-120:])
    S.shot("typed-value")

    # ---- the sound: silence nowhere, the block shapes only its own bars
    S.flush()
    p1 = os.path.join(S.scratch, "with.wav")
    S.call("render_offline", start=0, end=8 * BAR, path=p1)
    with_b = read_wav(p1)[1]
    for x in R.blocks(vol):
        S.call("block_set_on", block=x["id"], on=False)
    S.flush()
    p2 = os.path.join(S.scratch, "without.wav")
    S.call("render_offline", start=0, end=8 * BAR, path=p2)
    wo = read_wav(p2)[1]
    sr = 48000
    bar = 2 * sr
    m = 480
    rest = max(abs(a - b) for a, b in zip(with_b[0][: bar - m], wo[0][: bar - m]))
    S.check("sound", "outside_blocks_unchanged", rest == 0, f"max difference {rest}")
    d = rms([a - b for a, b in zip(with_b[0], wo[0])], bar, 3 * bar)
    S.check("sound", "inside_block_shaped", d > 1e-3, f"rms difference {d:.4f}")
    S.shot("blocks-off")
    for x in R.blocks(vol):
        S.call("block_set_on", block=x["id"], on=True)

    curve_bar(S, R, base, vol, pitch, X, ppb)

    # ---- over the audio
    S.call("ui_click", id=f"{base}.{vol}.name") if '"open":false' in str(R.nodes()[f"{base}.{vol}"]["value"]).replace(" ", "") else None
    S.call("ui_click", id=f"{base}.{vol}.over")
    S.shot("over-audio")
    before = R.blocks(vol)
    S.call("ui_click", x=X(4) + ppb * 0.25, y=clip[1] + clip[3] * 0.5)
    S.check("over", "click_on_the_audio_adds_a_point", R.blocks(vol) != before, "")
    S.shot("over-audio-edited")

    # ---- many rows, small tracks
    for t in ("time", "pan", "filter_cutoff", "crush"):
        try:
            ln = S.call("lane_add", track=lead, target=t)["created"]
            S.call("shape_set", target=ln, shape={"target": t, "rate": "half", "points": [{"x": 0, "y": 0.8}, {"x": 0.5, "y": 0.2, "bend": -0.4}, {"x": 1, "y": 0.8}]})
        except RuntimeError as e:
            S.check("many", f"add_{t}", False, e)
    rows = [k for k, v in R.nodes().items() if v.get("role") == "tool_row" and k.startswith(base)]
    S.check("many", "six_or_more_rows", len(rows) >= 6, len(rows))
    S.shot("many-rows")
    R.key("o", shift=True)
    S.check("fold", "shift_o_hides_rows", not [k for k, v in R.nodes().items() if v.get("role") == "tool_row"], "")
    S.shot("rows-hidden")
    R.key("o", shift=True)
    S.call("ui_click", id=f"{base}.{vol}.over")
    if True:
        S.call("ui_click", id=f"arrangement.track.{lead}.rows")  # closes the open row
        S.call("ui_click", id=f"arrangement.track.{lead}.rows")  # folds the rows into one line
    S.shot("one-line")
    S.call("ui_click", id=f"arrangement.track.{lead}.rows")
    S.call("ui_click", id=f"{base}.{vol}.name")

    # ---- clip tools: two clips, one row; a small track
    bass, med = ids["Bass"]
    for c in [k for k in R.nodes() if k.startswith(f"arrangement.track.{bass}.clip.") and k.count(".") == 4]:
        S.call("clip_trim", clip=int(c.split(".")[4]), start=0, length=3 * BAR, offset=0)
    c2 = S.call("clip_add", track=bass, media=med, start=4 * BAR, length=3 * BAR, name="Bass 2")["created"]
    c1 = next(c["id"] for t in S.call("project_get")["tracks"] if t["id"] == bass for c in t["clips"] if c["id"] != c2)
    l1 = S.call("lane_add", track=bass, clip=c1, target="volume")["created"]
    l2 = S.call("lane_add", track=bass, clip=c2, target="volume")["created"]
    for ln, y in ((l1, 0.2), (l2, 0.6)):
        S.call("shape_set", target=ln, shape={"target": "volume", "rate": "quarter", "points": [{"x": 0, "y": 1}, {"x": 1, "y": y}]})
    S.call("block_add", lane=l2, start=BAR, length=BAR)
    n = R.nodes()
    b2 = [v["bounds"] for k, v in n.items() if v.get("role") == "tool_block" and f".row.{l2}." in k]
    S.check("clips", "blocks_count_from_the_clip", b2 and abs(b2[0][0] - X(5)) < 1.5, b2)
    S.check("clips", "one_row_for_both", n[f"arrangement.track.{bass}.row.{l1}"]["bounds"][1] == n[f"arrangement.track.{bass}.row.{l2}"]["bounds"][1], "")
    S.shot("clip-tools")
    rz = f"arrangement.track.{bass}.header.resize"
    if rz in n:
        q = n[rz]["bounds"]
        R.drag((q[0] + q[2] / 2, q[1] + q[3] / 2), (q[0] + q[2] / 2, q[1] - 60))
        S.shot("small-track")
    else:
        S.check("clips", "resize_handle", False, [k for k in n if "resize" in k][:5])

    # ---- the bar with its tray and a selection, for the looks
    S.call("ui_click", id=f"{base}.{vol}.name")
    if '"open":false' in str(R.nodes()[f"{base}.{vol}"]["value"]).replace(" ", ""):
        S.call("ui_click", id=f"{base}.{vol}.name")
    S.call("ui_click", id=f"{base}.{vol}.block.{R.blocks(vol)[0]['id']}")
    if f"{base}.{vol}.tool.48" not in R.nodes():
        S.call("ui_click", id=f"{base}.{vol}.tool.4")
    R.key("a", cmd=True)

    # ---- every look
    looks = S.call("ui_theme_list")
    looks = looks.get("themes", looks) if isinstance(looks, dict) else looks
    for lk in looks:
        i = lk["id"] if isinstance(lk, dict) else lk
        S.call("ui_theme_set", id=i)
        S.shot(f"look-{i}")


if __name__ == "__main__":
    sys.exit(main())
