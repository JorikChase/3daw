#!/usr/bin/env python3
"""D110 / D112 user test + A/B for the 3MAGIC sound pipeline, over MCP.

Drives a running 3DAW the way Jorik would play it:

    HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan --port 7497
    python3 -I scripts/usertest_magic_sound.py --port 7497

1. build a source -> waterway -> vial -> output chain on the 3MAGIC grid
2. press play (engine_advance, no audio device) and check the output track sounds
3. stop, locate and loop: the balls sit exactly where song time says
4. edit the emitted pattern clip on the timeline and see the grid follow
5. render 4 bars (twice: bit-identical)
A/B: (A) the old free-running balls vs (B) time-locked balls on locate / loop / determinism;
travel delay unsnapped vs beat-snapped (two rendered WAVs).

Every step asserts and takes a screenshot. Writes docs/tests/magic-sound/{report.md,
results.json, shots/, audio/}. Standard library only.
"""
import argparse, json, os, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, Q  # noqa: E402

BAR = 4 * Q
SR = 48000


class Run:
    def __init__(self, m, out):
        self.m, self.out = m, out
        self.rows = []  # (step, check, ok, detail)
        self.shots = []
        self.data = {}

    def check(self, step, what, ok, detail=""):
        self.rows.append({"step": step, "check": what, "ok": bool(ok), "detail": str(detail)})
        print(("PASS " if ok else "FAIL ") + f"[{step}] {what}  {detail}")
        return ok

    def shot(self, name):
        time.sleep(0.35)
        p = os.path.join(self.out, "shots", name + ".png")
        try:
            self.m.shot(p)
            self.shots.append(name + ".png")
        except Exception as e:  # a failed screenshot is a finding, not a crash
            self.check("shots", f"screenshot {name}", False, e)

    def magic(self, op, **a):
        return self.m.call("magic", op=op, **a)

    def flush(self):
        """Transport requests reach the engine on its next cycle (no audio device: engine_advance)."""
        self.m.call("engine_advance", samples=1)
        time.sleep(0.08)

    def settle(self, pred, frames=60):
        """Poll `magic state` (one UI frame each) until pred(state)."""
        st = None
        for _ in range(frames):
            st = self.magic("state")
            if pred(st):
                return st
            time.sleep(0.03)
        return st


def read_wav(path):
    with wave.open(path, "rb") as w:
        n, ch, sw = w.getnframes(), w.getnchannels(), w.getsampwidth()
        raw = w.readframes(n)
    if sw == 4:
        x = struct.unpack(f"<{n * ch}f", raw)
    else:
        x = [v / 32768 for v in struct.unpack(f"<{n * ch}h", raw)]
    return [x[i] for i in range(0, len(x), ch)], raw


def read_any(path):
    """WAV reader that also handles WAVE_FORMAT_IEEE_FLOAT (the `wave` module rejects it)."""
    try:
        return read_wav(path)
    except wave.Error:
        b = open(path, "rb").read()
        i = 12
        ch, data = 2, b""
        while i < len(b):
            cid, sz = b[i:i + 4], struct.unpack("<I", b[i + 4:i + 8])[0]
            if cid == b"fmt ":
                ch = struct.unpack("<H", b[i + 10:i + 12])[0]
            if cid == b"data":
                data = b[i + 8:i + 8 + sz]
            i += 8 + sz + (sz & 1)
        x = struct.unpack(f"<{len(data) // 4}f", data)
        return [x[k] for k in range(0, len(x), ch)], data


def onset(x, thr=1e-4):
    for i, v in enumerate(x):
        if abs(v) > thr:
            return i
    return None


def peak(x):
    return max((abs(v) for v in x), default=0)


def bpos(balls):
    return [tuple(round(v, 4) for v in (b if isinstance(b, list) else (b["x"], b["y"], b["z"]))) for b in balls]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7497)
    ap.add_argument("--out", default="docs/tests/magic-sound")
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    for d in ("shots", "audio"):
        os.makedirs(os.path.join(out, d), exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-magic-sound", "version": "0"}})
    R = Run(m, out)
    audio = os.path.join(out, "audio")

    # ---------------------------------------------------------------- 1. build the chain
    m.call("workspace_switch", name="3magic")
    st0 = R.magic("state")
    ch0 = st0["elements"]["channel"]
    st = R.magic("route", name="waterway", x=2, y=1, x2=15, y2=1)
    R.check("build", "waterway (2,1)->(15,1) routed", st["status"] == "ok" and st["elements"]["channel"] == ch0 + 14, f"channels {ch0} -> {st['elements']['channel']}")
    R.magic("source", x=2, y=1, name="X...x...x.x.x...", n=48)
    R.magic("output", x=15, y=1, name="specimen")
    st = R.settle(lambda s: s["pipeline"]["synced"] and s["pipeline"]["emissions"] > 0)
    p = st["pipeline"]
    R.check("build", "source track + looping pattern clip created", p["source_track"] > 0 and p["emissions"] == 20, f"source_track {p['source_track']}, emissions {p['emissions']} (5 hits x 4 laps)")
    R.check("build", "output track created, arrivals synced", p["output_track"] > 0 and p["synced"] and p["arrivals"] == 20, f"output_track {p['output_track']}, arrivals {p['arrivals']}")
    R.check("build", "travel time = path / speed (13.5 tiles at 1.8 tiles/beat)", p["travel_beats"] and 6.5 < p["travel_beats"] < 8.5, f"travel {p['travel_beats']:.3f} beats")
    travel_raw = p["travel_beats"]
    R.shot("01-chain-built")
    R.magic("vial", x=8, y=1, name="pitch", n=7)
    R.magic("vial", x=11, y=1, name="filter", n=1500)
    st = R.settle(lambda s: s["pipeline"]["synced"] and all(v["device"] for v in s["pipeline"]["vials"] if v["kind"] == "filter") and s["pipeline"]["transpose"] == 7)
    p = st["pipeline"]
    keys = sorted({k for _, k in p["first_arrivals"]})
    R.check("build", "pitch vial +7 transposes the arrivals (48 -> 55)", p["transpose"] == 7 and keys == [55], f"keys {keys}")
    fv = [v for v in p["vials"] if v["kind"] == "filter"][0]
    R.check("build", "filter vial = a real EQ high-cut on the output track", fv["device"] > 0 and fv["passed"], f"device {fv['device']}, passed {fv['passed']}")
    proj = m.call("project_get")
    tracks = {t["name"]: t for t in proj.get("tracks", [])}
    outt = tracks.get("3MAGIC Out", {})
    kinds = [d.get("kind") for d in outt.get("devices", [])]
    R.check("build", "output is a normal track (mixer) with the stub patch + vial EQ", "specimen" in kinds and "eq" in kinds, f"devices {kinds}")
    R.data["first_arrivals"] = p["first_arrivals"]
    R.shot("02-vials")

    # ---------------------------------------------------------------- 2. play and hear
    spec = [d["id"] for d in outt.get("devices", []) if d.get("kind") == "specimen"][0]
    m.call("transport_locate", tick=0)
    R.flush()
    m.call("transport_play")
    levels, pos_seen = [], []
    for _ in range(24):  # 24 x 0.25 s = 6 s = 12 beats at 120 bpm (the first arrival is at ~7.2)
        m.call("engine_advance", samples=SR // 4)
        time.sleep(0.03)
        st = R.magic("state")
        pos_seen.append(len(st["pipeline"]["ball_positions"]))
        levels.append(round(m.call("instrument_readout", device=spec)["level"], 4))
    first_sound = next((i for i, l in enumerate(levels) if l > 1e-3), None)
    R.check("play", "balls on the map while playing", max(pos_seen) > 0, f"balls per 1/2 beat {pos_seen}")
    R.check("play", "silent until the first ball arrives, then the output's instrument plays", first_sound is not None and all(l < 1e-3 for l in levels[:14]), f"level per 1/2 beat {levels}; first sound at beat {(first_sound + 1) / 2 if first_sound is not None else None}")
    R.data["play_status"] = m.call("status_get")
    R.shot("03-playing")

    # ---------------------------------------------------------------- 3. stop, locate, loop
    stopped_at = R.magic("state")["playhead"]
    m.call("transport_stop")
    R.flush()
    R.magic("state")  # one frame sees the stop and asks to return to the start
    R.flush()
    st = R.settle(lambda s: s["playhead"] == 0, 20)
    R.check("stop", "stop returns to where play began (beat 0)", st["playhead"] == 0, f"stopped at {stopped_at / Q:.2f} beats -> {st['playhead'] / Q:.2f}")
    R.check("stop", "...and every ball with it: only the beat-0 ball, on the source tile", len(st["pipeline"]["ball_positions"]) == 1 and 2 <= st["pipeline"]["ball_positions"][0]["x"] <= 3, bpos(st["pipeline"]["ball_positions"]))
    R.shot("04-stopped-at-start")
    t = int(9.25 * Q)
    m.call("transport_locate", tick=t)
    R.flush()
    a1 = bpos(R.settle(lambda s: s["playhead"] == t, 10)["pipeline"]["ball_positions"])
    m.call("transport_locate", tick=int(3 * BAR))
    R.flush()
    R.settle(lambda s: s["playhead"] == 3 * BAR, 10)
    m.call("transport_locate", tick=t)
    R.flush()
    a2 = bpos(R.settle(lambda s: s["playhead"] == t, 10)["pipeline"]["ball_positions"])
    want = bpos(R.magic("balls", n=9.25)["balls"])
    R.check("locate", "locate puts every ball at its exact position (twice, via elsewhere)", a1 == a2 == want and len(want) > 0, f"{len(want)} balls at beat 9.25")
    R.shot("05-located-9.25")
    m.call("transport_loop", on=True, start=0, end=2 * BAR)
    m.call("transport_locate", tick=int(1.5 * BAR))
    R.flush()
    m.call("transport_play")
    m.call("engine_advance", samples=SR)  # 2 beats: wraps past 8 beats back to 0..
    s = m.call("status_get")
    st = R.magic("state")
    ph = st["playhead"]
    ok = ph < 2 * BAR and bpos(st["pipeline"]["ball_positions"]) == bpos(R.magic("balls", n=ph / Q)["balls"])
    R.check("loop", "loop wraps: balls follow the playhead back", ok, f"playhead {ph / Q:.3f} beats")
    R.data["loop_playhead_beats"] = ph / Q
    m.call("transport_stop")
    m.call("transport_loop", on=False)
    R.flush()
    R.shot("06-loop")

    # ---------------------------------------------------------------- 4. timeline edit
    proj = m.call("project_get")
    srct = [t for t in proj["tracks"] if t["name"] == "3MAGIC Source"][0]
    pat = [c for c in srct.get("midi_clips", []) if c.get("name") == "3MAGIC pattern"]
    R.check("timeline", "the emitter wrote a normal MIDI clip (shows in the arrangement)", len(pat) == 1, f"clips {[c.get('name') for c in srct.get('midi_clips', [])]}")
    notes = [n for n in srct.get("notes", []) if n["clip"] == pat[0]["id"]]
    first = min(notes, key=lambda n: n["tick"])
    em0 = R.magic("state")["pipeline"]["emissions"]
    m.call("notes_remove", notes=[first["id"]])
    st = R.settle(lambda s: s["pipeline"]["emissions"] == em0 - 4 and s["pipeline"]["synced"])
    R.check("timeline", "removing a pattern note on the timeline: grid loses one ball per lap, arrivals rewritten", st["pipeline"]["emissions"] == em0 - 4 and st["pipeline"]["synced"], f"emissions {em0} -> {st['pipeline']['emissions']}")
    nd = notes[1]
    m.call("note_move", note=nd["id"], tick=nd["tick"], key=60)
    st = R.settle(lambda s: any(k == 67 for _, k in s["pipeline"]["first_arrivals"]) and s["pipeline"]["synced"])
    R.check("timeline", "moving a note to C4 on the timeline: its ball (and arrival, +7 = 67) follows", any(k == 67 for _, k in st["pipeline"]["first_arrivals"]), st["pipeline"]["first_arrivals"][:3])
    m.call("workspace_switch", name="3daw_default")
    R.shot("07-timeline-clips")
    m.call("workspace_switch", name="3magic")
    R.shot("08-grid-after-edit")

    # ---------------------------------------------------------------- 5. render 4 bars
    f1 = os.path.join(audio, "first-pipeline.wav")
    f2 = os.path.join(audio, "first-pipeline-again.wav")
    m.call("render_offline", start=0, end=4 * BAR, path=f1)
    m.call("render_offline", start=0, end=4 * BAR, path=f2)
    x1, r1 = read_any(f1)
    x2, r2 = read_any(f2)
    R.check("render", "4-bar render is non-silent", peak(x1) > 0.01, f"peak {peak(x1):.3f}")
    R.check("render", "two renders are bit-identical", r1 == r2, f"{len(r1)} bytes")
    os.remove(f2)
    R.data["first_pipeline"] = {"peak": peak(x1), "onset_sample": onset(x1), "seconds": len(x1) / SR}

    # ---------------------------------------------------------------- A/B 1: free vs locked
    ab = {}
    for mode in ("free", "locked"):
        R.magic("mode", name=mode)
        m.call("transport_locate", tick=int(4 * Q))
        R.flush()
        if mode == "free":
            R.magic("step", n=1.3)  # wall clock passes (the old balls run on their own)
        p1 = R.settle(lambda s: s["playhead"] == 4 * Q, 10)
        p1 = bpos(p1.get("ball_positions") if mode == "free" else p1["pipeline"]["ball_positions"])
        m.call("transport_locate", tick=int(12 * Q))
        R.flush()
        if mode == "free":
            R.magic("step", n=2.1)
        m.call("transport_locate", tick=int(4 * Q))
        R.flush()
        p2 = R.settle(lambda s: s["playhead"] == 4 * Q, 10)
        p2 = bpos(p2.get("ball_positions") if mode == "free" else p2["pipeline"]["ball_positions"])
        ab[mode] = {"locate_same_twice": p1 == p2, "balls_1": p1, "balls_2": p2}
    R.magic("mode", name="locked")
    # renders: the old balls have no sound path at all (main), so their renders cannot carry them
    ab["locked"]["render_bit_identical"] = r1 == r2
    ab["free"]["render_bit_identical"] = None
    R.check("A/B free vs locked", "A (free-running): locating to the same song time twice gives different balls", not ab["free"]["locate_same_twice"], f"{ab['free']['balls_1'][:2]} vs {ab['free']['balls_2'][:2]}")
    R.check("A/B free vs locked", "B (time-locked): locating to the same song time twice gives identical balls", ab["locked"]["locate_same_twice"], f"{len(ab['locked']['balls_1'])} balls")
    R.data["ab_free_vs_locked"] = ab
    R.shot("09-ab-locked")

    # ---------------------------------------------------------------- A/B 2: travel snap
    snaps = {}
    for name in ("off", "beat"):
        R.magic("flow", name=name)
        st = R.settle(lambda s: s["pipeline"]["synced"] and (s["pipeline"]["snap_beats"] == (1 if name == "beat" else 0)))
        f = os.path.join(audio, f"travel-{name}.wav")
        m.call("render_offline", start=0, end=4 * BAR, path=f)
        x, _ = read_any(f)
        o = onset(x)
        tb = st["pipeline"]["travel_beats"]
        snaps[name] = {"travel_beats": tb, "onset_sample": o, "onset_beats": (o / (SR / 2)) if o is not None else None, "peak": peak(x), "first_arrivals": st["pipeline"]["first_arrivals"][:4]}
    # the first remaining pattern hit is at 1 beat (the beat-0 hit was removed above)
    for name in ("off", "beat"):
        s_ = snaps[name]
        exp = s_["first_arrivals"][0][0] / Q
        R.check("A/B snap", f"travel {name}: first note sounds at its arrival tick ({exp:.3f} beats)", s_["onset_beats"] is not None and abs(s_["onset_beats"] - exp) < 0.02, f"onset {s_['onset_beats']}")
    R.check("A/B snap", "beat snap lands arrivals on the beat grid, unsnapped does not", abs(snaps["beat"]["travel_beats"] - round(snaps["beat"]["travel_beats"])) < 1e-9 and abs(snaps["off"]["travel_beats"] - round(snaps["off"]["travel_beats"])) > 1e-3, f"off {snaps['off']['travel_beats']:.3f}, beat {snaps['beat']['travel_beats']:.3f}")
    R.data["ab_snap"] = snaps
    R.shot("10-snap-beat")

    # ---------------------------------------------------------------- click: one ball now
    m.call("transport_locate", tick=int(2 * Q))
    R.flush()
    em0 = R.magic("state")["pipeline"]["emissions"]
    R.magic("click", n=72)
    st = R.settle(lambda s: s["pipeline"]["emissions"] == em0 + 1 and s["pipeline"]["synced"])
    R.check("click", "click drops one ball at the playhead (a note in the 3MAGIC live clip)", st["pipeline"]["emissions"] == em0 + 1, f"emissions {em0} -> {st['pipeline']['emissions']}")
    R.shot("11-click")

    # ---------------------------------------------------------------- export
    passed = sum(r["ok"] for r in R.rows)
    res = {"passed": passed, "total": len(R.rows), "checks": R.rows, "shots": R.shots, "data": R.data}
    with open(os.path.join(out, "results.json"), "w") as f:
        json.dump(res, f, indent=1, default=str)
    print(f"\n{passed}/{len(R.rows)} checks passed")
    return 0 if passed == len(R.rows) else 1


if __name__ == "__main__":
    sys.exit(main())
