#!/usr/bin/env python3
"""D110 step 2 / D112 user test + A/B for the 3MAGIC sound pipeline, over MCP.

Drives a running 3DAW the way Jorik would play it:

    HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan
    python3 -I scripts/usertest_magic_step2.py --port <port from the log>

1. grid programming: click a source tile (a ball), MIDI keys into the armed source, the step
   editor (16 pads + velocity lane, clicked in the UI), transport (stop returns to start / pause)
2. every vial type on one chain (velocity, delay, chord, arp, reverb; filter and pitch again), each
   rendered to audio/vial-<kind>.wav and compared with the dry baseline
3. cauldron: ingredients -> patch (ZON contract) -> saved / loaded -> make ball -> output plays it
4. several outputs on one map, a mix of instruments (Specimen, the drum kit, the cauldron patch)
A/B: the same pattern programmed three ways (grid UI clicks, the MCP path, a normal MIDI clip on
the timeline): steps, time, identical arrivals and bit-identical renders.

Writes docs/tests/magic-step2/{report data: results.json, shots/, audio/}. Standard library only.
"""
import argparse, json, math, os, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, Q  # noqa: E402

BAR = 4 * Q
SR = 48000
PATTERN = "X...x...x.x.x..."


class Run:
    def __init__(self, m, out):
        self.m, self.out = m, out
        self.rows = []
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
        except Exception as e:
            self.check("shots", f"screenshot {name}", False, e)

    def magic(self, op, **a):
        return self.m.call("magic", op=op, **a)

    def flush(self, n=1):
        for _ in range(n):
            self.m.call("engine_advance", samples=256)
            time.sleep(0.05)

    def settle(self, pred, frames=80):
        st = None
        for _ in range(frames):
            st = self.magic("state")
            try:
                if pred(st):
                    return st
            except (KeyError, IndexError, TypeError):
                pass
            time.sleep(0.03)
        return st


# ------------------------------------------------------------------ audio helpers

def read_any(path):
    b = open(path, "rb").read()
    i, ch, bits, fmt, data = 12, 2, 32, 3, b""
    while i < len(b):
        cid, sz = b[i:i + 4], struct.unpack("<I", b[i + 4:i + 8])[0]
        if cid == b"fmt ":
            fmt, ch = struct.unpack("<HH", b[i + 8:i + 12])
            bits = struct.unpack("<H", b[i + 22:i + 24])[0]
        if cid == b"data":
            data = b[i + 8:i + 8 + sz]
        i += 8 + sz + (sz & 1)
    if bits == 32:
        x = struct.unpack(f"<{len(data) // 4}f", data)
    else:
        x = [v / 32768 for v in struct.unpack(f"<{len(data) // 2}h", data)]
    return [x[k] for k in range(0, len(x), ch)], [x[k + 1] if ch > 1 else x[k] for k in range(0, len(x), ch)], data


def write16(path, l, r):
    """Committed copies: 16-bit stereo (half the size of the 32-bit float renders)."""
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(SR)
        fr = bytearray()
        for a, b in zip(l, r):
            fr += struct.pack("<hh", max(-32768, min(32767, int(round(a * 32767)))), max(-32768, min(32767, int(round(b * 32767)))))
        w.writeframes(bytes(fr))


def peak(x):
    return max((abs(v) for v in x), default=0)


def rms(x):
    return math.sqrt(sum(v * v for v in x) / max(1, len(x)))


def onsets(x, thr=0.02, gap=2400):
    """Sample indices where the envelope (abs, 5 ms hold) rises above thr after >= gap quiet-ish."""
    out, last = [], -10 ** 9
    env = 0.0
    prev = 0.0
    for i, v in enumerate(x):
        env = max(abs(v), env * 0.9995)
        if env > thr and prev <= thr and i - last > gap:
            out.append(i)
            last = i
        prev = env
    return out


def zc_rate(x):
    """Zero crossings per second (a brightness / pitch proxy)."""
    n = sum(1 for a, b in zip(x, x[1:]) if (a < 0) != (b < 0))
    return n * SR / max(1, len(x))


# ------------------------------------------------------------------ the test

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7497)
    ap.add_argument("--out", default="docs/tests/magic-step2")
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    for d in ("shots", "audio"):
        os.makedirs(os.path.join(out, d), exist_ok=True)
    tmp = os.path.join(out, ".tmp")
    os.makedirs(tmp, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-magic-step2", "version": "0"}})
    R = Run(m, out)
    audio = os.path.join(out, "audio")

    def render(name, bars=3, keep=True):
        f = os.path.join(tmp, name + ".wav")
        m.call("render_offline", start=0, end=bars * BAR, path=f)
        l, r, raw = read_any(f)
        if keep:
            write16(os.path.join(audio, name + ".wav"), l, r)
        return l, r, raw

    def proj_tracks():
        return {t["name"]: t for t in m.call("project_get").get("tracks", [])}

    def pipe(st):
        return st["pipeline"]

    def synced(st):
        p = pipe(st)
        return p["synced"] and not any(s["pending"] for s in p["sources"])

    m.call("workspace_switch", name="3magic")
    R.magic("state")
    # chain A: (2,1) -> (15,1), fast flow so renders stay short
    st = R.magic("route", name="waterway", x=2, y=1, x2=15, y2=1)
    R.check("build", "waterway A (2,1)->(15,1) routed", st["status"] == "ok", st["status"])
    R.magic("flow", n=2, name="beat")
    R.magic("source", x=2, y=1, n=48)
    R.magic("output", x=15, y=1, name="specimen")
    st = R.settle(lambda s: pipe(s)["sources"][0]["track"] > 0 and pipe(s)["outputs"][0]["track"] > 0 and synced(s))
    p = pipe(st)
    R.check("build", "source + output tracks exist (empty pattern: no balls yet)", p["sources"][0]["track"] > 0 and p["outputs"][0]["track"] > 0 and p["emissions"] == 0, f"tracks {p['sources'][0]['track']} / {p['outputs'][0]['track']}, emissions {p['emissions']}")
    travel = p["sources"][0]["travel_beats"]
    R.data["travel_beats"] = travel
    R.shot("01-empty-source")

    # ---------------------------------------------------------------- 1a. click a source tile
    tree = m.tree()
    tile = tree.get("magic.tile.2.1.channel")
    R.magic("tool", name="lift")  # any non-routing tool: a click on a source drops a ball
    m.call("transport_locate", tick=int(2 * Q))
    R.flush()
    R.settle(lambda s: s["playhead"] == 2 * Q, 10)
    # the raised terrace south of (2,1) covers the lower half of that tile's diamond: click its
    # visible upper half (finding: the tree's tile bounds include the occluded part)
    b = tile["bounds"]
    m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] * 0.2)
    st = R.settle(lambda s: pipe(s)["emissions"] == 1 and synced(s))
    p = pipe(st)
    R.check("grid UI", "clicking the source tile drops one ball (a note at the playhead in the live clip)", tile is not None and p["emissions"] == 1, f"emissions {p['emissions']}, first arrival {p['outputs'][0]['first_arrivals'][:1]}")
    arr = p["outputs"][0]["first_arrivals"]
    R.check("grid UI", "…and it arrives travel beats after the click (2 + travel)", len(arr) == 1 and arr[0][0] == int(round((2 + travel) * Q)), f"arrival tick {arr[0][0] if arr else None} = {arr[0][0] / Q if arr else 0:.2f} beats")
    tr = proj_tracks()
    live = [c for c in tr["3MAGIC Source"].get("midi_clips", []) if c.get("name") == "3MAGIC live"]
    R.check("grid UI", "the click is an ordinary note in the 3MAGIC live clip (timeline)", len(live) == 1, f"clips {[c.get('name') for c in tr['3MAGIC Source'].get('midi_clips', [])]}")
    R.shot("02-click-tile")

    # ---------------------------------------------------------------- 1b. MIDI keys into the armed source
    st = R.magic("select", x=2, y=1)
    R.settle(lambda s: proj_tracks()["3MAGIC Source"].get("arm"), 20)
    armed = proj_tracks()["3MAGIC Source"].get("arm")
    R.check("MIDI keys", "selecting a source arms its track", armed, f"arm {armed}")
    m.call("transport_locate", tick=int(3 * Q))
    R.flush()
    R.settle(lambda s: s["playhead"] == 3 * Q, 10)
    em0 = pipe(R.magic("state"))["emissions"]
    R.magic("key", n=60, z=110)
    R.magic("state")  # the frame issues the key as hardware MIDI input
    R.flush(2)  # the engine reads it, taps the note-on on the armed track
    st = R.settle(lambda s: pipe(s)["emissions"] == em0 + 1 and synced(s))
    p = pipe(st)
    keys = [k for _, k, _ in p["outputs"][0]["first_arrivals"]]
    R.check("MIDI keys", "a MIDI key on the armed source drops a ball at the key press", p["emissions"] == em0 + 1 and 60 in keys, f"emissions {em0} -> {p['emissions']}, arrival keys {keys}")
    R.data["midi_key_arrivals"] = p["outputs"][0]["first_arrivals"]
    R.shot("03-midi-key")

    # ---------------------------------------------------------------- 1c. step editor in the UI
    # clear the live clip notes so only the pattern plays (A/B wants pure patterns)
    tr = proj_tracks()
    src_t = tr["3MAGIC Source"]
    live_id = [c for c in src_t["midi_clips"] if c.get("name") == "3MAGIC live"][0]["id"]
    ids = [n["id"] for n in src_t.get("notes", []) if n["clip"] == live_id]
    if ids:
        m.call("notes_remove", notes=ids)
    R.settle(lambda s: pipe(s)["emissions"] == 0 and synced(s))

    def program_ui(pattern):
        """Step pads (click toggles on at 102) + velocity lane click at the top for accents."""
        t0 = time.time()
        actions = 0
        tree = m.tree()
        for k, ch in enumerate(pattern):
            if ch in "xX":
                m.call("ui_click", id=f"magic.step.{k}")
                actions += 1
        R.magic("state")
        tree = m.tree()
        for k, ch in enumerate(pattern):
            if ch == "X":
                rx, ry, rw, rh = tree[f"magic.vel.{k}"]["bounds"]
                m.call("ui_click", x=rx + rw / 2, y=ry + 1.5)
                actions += 1
        st = R.settle(lambda s: synced(s) and pipe(s)["emissions"] > 0)
        return st, actions, time.time() - t0

    def clear_pattern():
        R.magic("steps", name="." * 16)
        return R.settle(lambda s: synced(s) and pipe(s)["emissions"] == 0)

    st, n_ui, t_ui = program_ui(PATTERN)
    p = pipe(st)
    want = [127 if c == "X" else 102 if c == "x" else 0 for c in PATTERN]
    R.check("step editor", "16 pads + velocity lane clicked in the UI write the pattern clip", p["sources"][0]["steps"] == want, f"steps {p['sources'][0]['steps']}")
    R.check("step editor", "the pattern repeats: one bar looping over the 4-bar clip (5 hits x 4 laps)", p["emissions"] == 20, f"emissions {p['emissions']}")
    tree = m.tree()
    R.check("step editor", "the UI tree shows the step states (checked pads, velocity values)", tree["magic.step.0"].get("states", {}).get("checked") and tree["magic.vel.0"].get("value") in ("127", 127), f"step0 {tree['magic.step.0'].get('value')}, vel0 {tree['magic.vel.0'].get('value')}")
    ab = {"grid_ui": {"actions": n_ui, "seconds": round(t_ui, 2), "steps": p["sources"][0]["steps"], "arrivals_hash": p["outputs"][0]["arrivals_hash"], "arrivals": p["outputs"][0]["arrivals"]}}
    R.shot("04-step-editor")
    # toggling a pad off in the UI
    m.call("ui_click", id="magic.step.4")
    st = R.settle(lambda s: synced(s) and pipe(s)["sources"][0]["steps"][4] == 0)
    R.check("step editor", "clicking an on pad turns it off (one ball fewer per lap)", pipe(st)["emissions"] == 16, f"emissions {pipe(st)['emissions']}")
    m.call("ui_click", id="magic.step.4")
    R.settle(lambda s: synced(s) and pipe(s)["sources"][0]["steps"][4] == 102)

    # ---------------------------------------------------------------- 1d. transport: return to start / pause
    m.call("transport_locate", tick=0)
    R.flush()
    R.settle(lambda s: s["playhead"] == 0, 10)
    m.call("ui_click", id="magic.play")
    R.magic("state")
    R.flush()
    for _ in range(6):
        m.call("engine_advance", samples=SR // 4)
    st = R.magic("state")
    played = st["playhead"]
    n_play = len(pipe(st)["ball_positions"])
    m.call("ui_click", id="magic.stop")
    R.magic("state")
    R.flush()
    R.magic("state")
    R.flush()
    st = R.settle(lambda s: s["playhead"] == 0, 30)
    R.check("transport", "Play then Stop in the grid: the playhead and every ball return to the start", st["playhead"] == 0 and played > 0, f"played to {played / Q:.2f} beats, back to {st['playhead'] / Q:.2f}; balls {n_play} -> {len(pipe(st)['ball_positions'])}")
    R.shot("05-stopped-at-start")
    m.call("ui_click", id="magic.return")  # pause mode
    st = R.magic("state")
    R.check("transport", "To start / Pause toggles the stop mode", pipe(st)["return_to_start"] is False, pipe(st)["return_to_start"])
    m.call("ui_click", id="magic.play")
    R.magic("state")
    R.flush()
    for _ in range(5):
        m.call("engine_advance", samples=SR // 4)
    m.call("ui_click", id="magic.stop")
    R.magic("state")
    R.flush(2)
    st = R.settle(lambda s: s["playhead"] > 0 and not m.call("status_get").get("playing"), 20)
    ph = st["playhead"]
    want_b = [(b["x"], b["y"]) for b in R.magic("balls", n=ph / Q)["balls"]]
    got_b = [(b["x"], b["y"]) for b in pipe(st)["ball_positions"]]
    R.check("transport", "in pause mode stop leaves the playhead, and the balls stay exactly where it says", ph > 0 and want_b == got_b, f"paused at {ph / Q:.3f} beats, {len(got_b)} balls")
    R.shot("06-paused")
    R.magic("transport", name="start")
    m.call("transport_locate", tick=0)
    R.flush()

    # ---------------------------------------------------------------- A/B: three ways to program the same pattern
    # B: the MCP path
    clear_pattern()
    t0 = time.time()
    R.magic("steps", name=PATTERN)
    st = R.settle(lambda s: synced(s) and pipe(s)["emissions"] == 20)
    t_mcp = time.time() - t0
    p = pipe(st)
    ab["mcp"] = {"actions": 1, "seconds": round(t_mcp, 2), "steps": p["sources"][0]["steps"], "arrivals_hash": p["outputs"][0]["arrivals_hash"], "arrivals": p["outputs"][0]["arrivals"]}
    mcp_render = render("ab-mcp", keep=False)
    # C: a normal MIDI clip on the timeline (notes_add into the pattern clip, like the piano roll)
    clear_pattern()
    t0 = time.time()
    tr = proj_tracks()
    pc = [c for c in tr["3MAGIC Source"]["midi_clips"] if c.get("name") == "3MAGIC pattern"][0]
    six = Q // 4
    notes = [{"tick": k * six, "length": six, "key": 48, "velocity": (127 if c == "X" else 102) / 127} for k, c in enumerate(PATTERN) if c in "xX"]
    m.call("notes_add", clip=pc["id"], notes=notes)
    st = R.settle(lambda s: synced(s) and pipe(s)["emissions"] == 20)
    t_tl = time.time() - t0
    p = pipe(st)
    ab["timeline"] = {"actions": 1, "seconds": round(t_tl, 2), "steps": p["sources"][0]["steps"], "arrivals_hash": p["outputs"][0]["arrivals_hash"], "arrivals": p["outputs"][0]["arrivals"]}
    tl_render = render("ab-timeline", keep=False)
    # A again (render), the grid UI
    clear_pattern()
    st, n_ui2, t_ui2 = program_ui(PATTERN)
    ui_render = render("ab-grid-ui", keep=True)
    p = pipe(st)
    ab["grid_ui"]["render_check_hash"] = p["outputs"][0]["arrivals_hash"]
    same_steps = ab["grid_ui"]["steps"] == ab["mcp"]["steps"] == ab["timeline"]["steps"]
    same_arr = ab["grid_ui"]["arrivals_hash"] == ab["mcp"]["arrivals_hash"] == ab["timeline"]["arrivals_hash"] == p["outputs"][0]["arrivals_hash"]
    same_audio = ui_render[2] == mcp_render[2] == tl_render[2]

    def first_diff(a_, b_):
        for i in range(0, min(len(a_), len(b_)), 4):
            if a_[i:i + 4] != b_[i:i + 4]:
                return i // 8  # stereo float frames
        return None
    ab["first_diff_frame"] = {"ui_vs_mcp": first_diff(ui_render[2], mcp_render[2]), "ui_vs_timeline": first_diff(ui_render[2], tl_render[2]), "mcp_vs_timeline": first_diff(mcp_render[2], tl_render[2])}
    R.check("A/B program", "grid UI, MCP and a timeline clip give the same steps", same_steps, ab["grid_ui"]["steps"])
    R.check("A/B program", "…the same arrivals (hash) on the output track", same_arr, f"{ab['grid_ui']['arrivals_hash']} / {ab['mcp']['arrivals_hash']} / {ab['timeline']['arrivals_hash']}")
    # Specimen seeds each voice's noise and unison phases from the note id (dsp/inst.zig), and
    # each path writes new notes (new ids): so the audio is the same notes with different
    # per-note noise, not bit-identical. Measure how far apart they are.
    def diff_db(x, y):
        d = rms([a_ - b_ for a_, b_ in zip(x, y)])
        return 20 * math.log10(max(d, 1e-12) / max(rms(x), 1e-12))
    def env(x, w=960):
        return [rms(x[i:i + w]) for i in range(0, len(x) - w, w)]

    def corr(x, y):
        mx, my = sum(x) / len(x), sum(y) / len(y)
        sxy = sum((a_ - mx) * (b_ - my) for a_, b_ in zip(x, y))
        sx = math.sqrt(sum((a_ - mx) ** 2 for a_ in x))
        sy = math.sqrt(sum((b_ - my) ** 2 for b_ in y))
        return sxy / max(sx * sy, 1e-12)
    e_ui, e_mcp, e_tl = env(ui_render[0]), env(mcp_render[0]), env(tl_render[0])
    dd = {"ui_vs_mcp_db": diff_db(ui_render[0], mcp_render[0]), "ui_vs_timeline_db": diff_db(ui_render[0], tl_render[0]),
          "envelope_corr_ui_mcp": corr(e_ui, e_mcp), "envelope_corr_ui_timeline": corr(e_ui, e_tl), "rms": [rms(ui_render[0]), rms(mcp_render[0]), rms(tl_render[0])]}
    ab["audio_difference"] = dd
    R.check("A/B program", "…and the same audio: 20 ms envelopes match; samples differ only by Specimen's per-note-id noise", dd["envelope_corr_ui_mcp"] > 0.95 and dd["envelope_corr_ui_timeline"] > 0.95 and peak(ui_render[0]) > 0.01, f"bit-identical {same_audio}; envelope correlation {dd['envelope_corr_ui_mcp']:.3f} / {dd['envelope_corr_ui_timeline']:.3f}; sample difference {dd['ui_vs_mcp_db']:.1f} / {dd['ui_vs_timeline_db']:.1f} dB re signal")
    ab["verdict"] = {"same_steps": same_steps, "same_arrivals": same_arr, "bit_identical_audio": same_audio}
    R.data["ab_programming"] = ab
    R.shot("07-ab-pattern")
    dry = ui_render

    # ---------------------------------------------------------------- 2. vial types
    vial_data = {}
    base_l = dry[0]
    on_base = onsets(base_l)
    vial_data["dry"] = {"peak": peak(base_l), "rms": rms(base_l), "onsets": len(on_base), "zc_per_s": zc_rate(base_l)}
    write16(os.path.join(audio, "vial-none.wav"), dry[0], dry[1])

    def vial_case(kind, n=0, z=-1, x=8):
        R.magic("vial", x=x, y=1, name=kind, n=n, z=z)
        st = R.settle(lambda s: synced(s) and any(v["kind"] == kind and v["passed"] for v in pipe(s)["vials"]), 120)
        time.sleep(0.2)
        st = R.settle(lambda s: synced(s), 60)
        l, r, _ = render(f"vial-{kind}")
        p = pipe(st)
        p["_tracks"] = proj_tracks()
        R.shot(f"08-vial-{kind}")
        R.magic("vial", x=x, y=1, name="off")
        R.settle(lambda s: synced(s) and not s["pipeline"]["vials"], 120)
        return p, l, r

    # velocity -12 dB
    p, l, r = vial_case("velocity", n=-12)
    vel = [v for _, _, v in p["outputs"][0]["first_arrivals"]]
    vial_data["velocity"] = {"arrival_vel": vel[:5], "peak": peak(l), "rms": rms(l)}
    R.check("vials", "velocity -12 dB: arrivals at a quarter of the velocity, the render is quieter", max(vel) <= 32 and rms(l) < 0.8 * vial_data["dry"]["rms"], f"velocities {vel[:5]}, rms {vial_data['dry']['rms']:.4f} -> {rms(l):.4f}")
    # delay: echo balls
    p, l, r = vial_case("delay", n=0.5, z=2)
    ob = onsets(l)
    vial_data["delay"] = {"arrivals": p["outputs"][0]["arrivals"], "onsets": len(ob)}
    R.check("vials", "delay 1/2 beat x2: every ball gets two echo balls (3x arrivals, echoes 0.6x, 0.36x)", p["outputs"][0]["arrivals"] == 60, f"arrivals {p['outputs'][0]['arrivals']} (dry 20), onsets {len(on_base)} -> {len(ob)}")
    # chord: minor triad
    p, l, r = vial_case("chord", n=1)
    fa = p["outputs"][0]["first_arrivals"]
    t0_ = fa[0][0]
    ch = sorted(k for t, k, _ in fa if t == t0_)
    vial_data["chord"] = {"first_chord": ch, "arrivals": p["outputs"][0]["arrivals"], "rms": rms(l)}
    R.check("vials", "chord (minor): each ball splits into a triad 48-51-55", ch == [48, 51, 55] and p["outputs"][0]["arrivals"] == 60, f"first chord {ch}, arrivals {p['outputs'][0]['arrivals']}")
    # arp: 4 per beat, 4 steps (root + octave for a single note)
    p, l, r = vial_case("arp", n=4, z=4)
    fa = p["outputs"][0]["first_arrivals"]
    dts = [fa[i + 1][0] - fa[i][0] for i in range(3)]
    vial_data["arp"] = {"first": fa[:4], "onsets": len(onsets(l))}
    R.check("vials", "arpeggiator 1/16 x4: a ball becomes 4 sixteenths alternating root and octave", [k for _, k, _ in fa[:4]] == [48, 60, 48, 60] and dts == [Q // 4] * 3, f"first {fa[:4]}")
    # chord then arp (two vials in pass order): an arpeggiated triad
    R.magic("vial", x=6, y=1, name="chord", n=0)
    p, l, r = vial_case("arp", n=4, z=4, x=10)
    R.magic("vial", x=6, y=1, name="off")
    R.settle(lambda s: synced(s) and not pipe(s)["vials"], 120)
    fa = p["outputs"][0]["first_arrivals"]
    vial_data["chord_arp"] = {"first": fa[:4]}
    R.check("vials", "chord then arp (pass order): C E G C' one per sixteenth", [k for _, k, _ in fa[:4]] == [48, 52, 55, 48], f"first {fa[:4]}")
    os.replace(os.path.join(audio, "vial-arp.wav"), os.path.join(audio, "vial-chord-arp.wav"))
    p, l, r = vial_case("arp", n=4, z=4)  # the plain arp render again (it was replaced)
    # reverb send
    p, l, r = vial_case("reverb", n=-3)
    tr = p["_tracks"]
    rev = tr.get("3MAGIC Reverb", {})
    out_t = tr["3MAGIC Out"]
    sends = [x for x in out_t.get("sends", []) if x.get("target")]
    tail = rms(l[int(len(l) * 0.8):])
    vial_data["reverb"] = {"return_role": rev.get("role"), "return_devices": [d.get("kind") for d in rev.get("devices", [])], "sends": sends, "rms": rms(l), "tail_rms": tail, "dry_tail_rms": rms(base_l[int(len(base_l) * 0.8):])}
    R.check("vials", "reverb: a real return track with a reverb, the output sends to it", rev.get("role") in ("ret", "return") and "reverb" in vial_data["reverb"]["return_devices"] and len(sends) > 0, f"role {rev.get('role')}, devices {vial_data['reverb']['return_devices']}, sends {sends}")
    R.check("vials", "…and the render has more energy (wet) than dry", rms(l) > vial_data["dry"]["rms"] * 1.02, f"rms {vial_data['dry']['rms']:.4f} -> {rms(l):.4f}")
    st = R.settle(lambda s: synced(s), 60)
    time.sleep(0.3)
    sends_after = [x for x in proj_tracks()["3MAGIC Out"].get("sends", []) if x.get("target")]
    R.check("vials", "…taking the vial away removes the send", not sends_after, f"sends {sends_after}")
    # filter (real EQ) and pitch, for completeness
    p, l, r = vial_case("filter", n=500)
    vial_data["filter"] = {"zc_per_s": zc_rate(l), "dry_zc_per_s": vial_data["dry"]["zc_per_s"]}
    R.check("vials", "filter 500 Hz: a real EQ high-cut, the render is darker", zc_rate(l) < vial_data["dry"]["zc_per_s"] * 0.9, f"zero crossings/s {vial_data['dry']['zc_per_s']:.0f} -> {zc_rate(l):.0f}")
    p, l, r = vial_case("pitch", n=12)
    keys = sorted({k for _, k, _ in p["outputs"][0]["first_arrivals"]})
    vial_data["pitch"] = {"keys": keys, "zc_per_s": zc_rate(l)}
    R.check("vials", "pitch +12: arrivals an octave up", keys == [60], f"keys {keys}")
    R.data["vials"] = vial_data

    # ---------------------------------------------------------------- 3. cauldron -> patch -> make ball
    for ing in ("ember", "frost", "quartz"):
        st = R.magic("cauldron", name=ing)
    cz = pipe(st)["cauldron"]
    R.check("cauldron", "ingredients in the cauldron brew a patch (ZON contract)", cz["ingredients"] == ["ember", "frost", "quartz"] and cz["patch"] and ".format = \"3daw-patch\"" in cz["patch"], f"ingredients {cz['ingredients']}")
    zon_path = os.path.join(out, "cauldron-patch.zon")
    R.magic("patch", name="save:" + zon_path)
    saved = open(zon_path).read()
    R.check("cauldron", "the patch saves as a ZON file the panel can read", saved.strip() == cz["patch"].strip(), f"{len(saved)} bytes")
    R.magic("cauldron", name="clear")
    st = R.magic("patch", name=zon_path)
    R.check("cauldron", "…and loads back (the panel's file) as the current patch", pipe(st)["cauldron"]["patch"].strip() == saved.strip(), "round trip equal")
    # chain C: (18,1) -> (18,10), the ball made from the patch
    st = R.magic("route", name="waterway", x=18, y=1, x2=18, y2=10)
    R.magic("make_ball", x=18, y=1, x2=18, y2=10, name="x.x.x.x.........")
    st = R.settle(lambda s: len(pipe(s)["outputs"]) == 2 and pipe(s)["outputs"][1]["track"] > 0 and synced(s), 200)
    p = pipe(st)
    o2 = p["outputs"][1]
    tr = proj_tracks()
    t2 = tr.get("3MAGIC Out 2", {})
    kinds = [d.get("kind") for d in t2.get("devices", [])]
    R.check("cauldron", "make ball: a new source + an output track playing the patch (Specimen + its FX)", o2["patch"] and "specimen" in kinds and "saturator" in kinds and "reverb" in kinds, f"patch {o2['patch']}, devices {kinds}")
    spec = [d for d in t2.get("devices", []) if d.get("kind") == "specimen"]
    R.data["cauldron"] = {"zon": saved, "output_devices": kinds, "specimen": spec[0] if spec else None, "arrivals": o2["arrivals"]}
    R.shot("09-make-ball")

    # ---------------------------------------------------------------- 4. several outputs, mixed instruments
    st = R.magic("route", name="waterway", x=2, y=15, x2=15, y2=15)
    R.magic("source", x=2, y=15, name="x...x...x...x.x.", n=36)
    R.magic("output", x=15, y=15, name="drums")
    st = R.settle(lambda s: len(pipe(s)["outputs"]) == 3 and pipe(s)["outputs"][2]["track"] > 0 and synced(s), 200)
    time.sleep(0.5)
    st = R.settle(lambda s: synced(s), 60)
    p = pipe(st)
    tr = proj_tracks()
    t3 = tr.get("3MAGIC Out 3", {})
    kinds3 = [d.get("kind") for d in t3.get("devices", [])]
    n_pads = len(t3.get("pads", []))
    n_zones = len(t3.get("zones", []))
    insts = [o["instrument"] for o in p["outputs"]]
    R.check("outputs", "three outputs on one map, three instruments (Specimen, cauldron patch, drum kit)", len(p["outputs"]) == 3 and insts == ["specimen", "specimen", "drums"] and "drums" in kinds3, f"instruments {insts}, patch {[o['patch'] for o in p['outputs']]}")
    R.check("outputs", "the drum output loaded the factory kit (pads with samples)", n_zones > 0, f"pads {n_pads}, zones {n_zones}")
    R.check("outputs", "each source reaches its own output", [s["reaches"] for s in p["sources"]] == [0, 1, 2], [s["reaches"] for s in p["sources"]])
    R.check("outputs", "every output's arrivals clip is in step", all(o["synced"] and o["arrivals"] > 0 for o in p["outputs"]), [(o["arrivals"], o["synced"]) for o in p["outputs"]])
    l, r, raw = render("mix-three-outputs", bars=4)
    l2, r2, raw2 = render("mix-three-outputs-again", bars=4, keep=False)
    R.check("outputs", "the 4-bar mix of all three renders non-silent and bit-identical twice", peak(l) > 0.01 and raw == raw2, f"peak {peak(l):.3f}, {len(raw)} bytes")
    R.data["outputs"] = {"outputs": [{k: o[k] for k in ("tile", "track", "instrument", "patch", "arrivals", "feeds")} for o in p["outputs"]], "drum_pads": n_pads, "drum_zones": n_zones, "mix_peak": peak(l), "mix_rms": rms(l)}
    # per-output solo renders (the mix of instrument types)
    tids = [o["track"] for o in p["outputs"]]
    for i, tid in enumerate(tids):
        for j, other in enumerate(tids):
            m.call("track_set_mute", track=other, on=(j != i))
        time.sleep(0.2)
        l, r, _ = render(f"output-{i + 1}-{p['outputs'][i]['instrument']}" + ("-patch" if p["outputs"][i]["patch"] else ""), bars=4)
        R.data["outputs"][f"out{i + 1}_peak"] = peak(l)
    for other in tids:
        m.call("track_set_mute", track=other, on=False)
    R.check("outputs", "each output renders on its own (solo renders non-silent)", all(R.data["outputs"][f"out{i + 1}_peak"] > 0.005 for i in range(3)), {k: round(v, 4) for k, v in R.data["outputs"].items() if k.endswith("_peak")})
    R.shot("10-three-outputs")
    m.call("workspace_switch", name="3daw_default")
    R.shot("11-timeline-tracks")
    m.call("workspace_switch", name="3magic")

    # ---------------------------------------------------------------- export
    for f in os.listdir(tmp):
        os.remove(os.path.join(tmp, f))
    os.rmdir(tmp)
    passed = sum(r["ok"] for r in R.rows)
    res = {"passed": passed, "total": len(R.rows), "checks": R.rows, "shots": R.shots, "data": R.data}
    with open(os.path.join(out, "results.json"), "w") as f:
        json.dump(res, f, indent=1, default=str)
    print(f"\n{passed}/{len(R.rows)} checks passed")
    return 0 if passed == len(R.rows) else 1


if __name__ == "__main__":
    sys.exit(main())
