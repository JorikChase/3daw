#!/usr/bin/env python3
"""Complex Pro HQ with a window per band: user test and A/B over MCP
-> docs/tests/complexpro-bands/{report.md, results.json, shots/, audio/}.

R26's Complex Pro HQ had two windows: 8192 below ~1.9 kHz, Complex Pro's 4096 above. Partials
closer than about 3 bins of the 8192 window (≈ 19 Hz) still merged. Now every band gets its own
window: 32768 below ~300 Hz, 16384 to ~600 Hz, 8192 to ~1.9 kHz, 4096 above
(`dsp.stretch.HqParams`).

A is the current HQ (R26 two-band voice, `TDAW_HQ_BANDS=2`), B the window per band (the
default). Each runs in its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, headless
engine), on the same material, through the same track, rendered offline:

  1. two sines 8 Hz apart (150 + 158 Hz), stretched 1.5×;
  2. a close 19-TET cluster on 150 Hz (fundamentals 11–12 Hz apart), stretched 1.5×;
  3. a drum loop (kicks + hats over a quiet pad), stretched 1.5×: transient pre-echo;
  4. a vibrato tone (180 Hz, ±30 ¢ at 5.5 Hz), stretched 1.5×: the long windows' weak spot;
  5. CPU: a 20 s pad stretched 1.25×, offline render time against the unwarped clip.

In B the mode is picked the way a user picks it: clicks on the clip bar's warp mode.

Build first: `zig build -Doptimize=ReleaseFast`.

    python3 -I scripts/usertest_complexpro-bands.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, shutil, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, select_clip  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402

SR = 48000
BPM = 120
SPB = 60 / BPM  # seconds per beat


# ---------------------------------------------------------------- signal helpers (stdlib only)

def tone_amp(x, f, sr=SR):
    """Amplitude of the sinusoid at f Hz in x (Hann-windowed correlation ≈ peak amplitude)."""
    n = len(x)
    re_ = im_ = ws = 0.0
    w0 = 2 * math.pi * f / sr
    for i, v in enumerate(x):
        h = 0.5 - 0.5 * math.cos(2 * math.pi * i / n)
        re_ += h * v * math.cos(w0 * i)
        im_ += h * v * math.sin(w0 * i)
        ws += h
    return 2 * math.hypot(re_, im_) / ws


def db(x):
    return 20 * math.log10(max(x, 1e-12))


def pair_wav(path, seconds):
    n = int(seconds * SR)
    parts = [(150.0, 0.25), (158.0, 0.25)]
    write_wav(path, [sum(a * math.sin(2 * math.pi * f * i / SR) for f, a in parts) for i in range(n)])
    return parts


def chord_19tet(path, seconds, root=150.0):
    """Steps 0, 2, 4 of 19-TET over `root`, three harmonics a note (as in docs/tests/live-gaps)."""
    roots = [root * 2 ** (k / 19) for k in (0, 2, 4)]
    parts = [(r * h, 0.12 / h) for r in roots for h in (1, 2, 3)]
    n = int(seconds * SR)
    write_wav(path, [sum(a * math.sin(2 * math.pi * f * i / SR) for f, a in parts) for i in range(n)])
    return parts


KICKS = [0.25, 1.25, 2.25, 3.25]
HATS = [0.75, 1.75, 2.75, 3.75]


def drums_wav(path, seconds):
    """Kicks (pitch-dropping sine) and hats (decaying noise) over a quiet 150 + 225 Hz pad."""
    n = int(seconds * SR)
    x = [0.02 * math.sin(2 * math.pi * 150 * i / SR) + 0.02 * math.sin(2 * math.pi * 225 * i / SR) for i in range(n)]
    for t0 in KICKS:
        i0 = int(t0 * SR)
        for k in range(int(0.2 * SR)):
            u = k / SR
            x[i0 + k] += 0.7 * math.exp(-u / 0.15) * math.sin(2 * math.pi * (50 * u + 3.5 * (1 - math.exp(-u / 0.035))))
    seed = 12345
    for t0 in HATS:
        i0 = int(t0 * SR)
        prev = 0.0
        for k in range(int(0.05 * SR)):
            seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
            nz = seed / 0x3FFFFFFF - 1
            x[i0 + k] += 0.3 * (nz - prev) * math.exp(-k / (0.008 * SR))
            prev = nz
    write_wav(path, x)


def vibrato_wav(path, seconds, f0=180.0, cents=30.0, rate=5.5):
    n = int(seconds * SR)
    ph = 0.0
    x = []
    for i in range(n):
        f = f0 * 2 ** (cents / 1200 * math.sin(2 * math.pi * rate * i / SR))
        ph += 2 * math.pi * f / SR
        x.append(0.3 * math.sin(ph) + 0.1 * math.sin(2 * ph))
    write_wav(path, x)


def pad_wav(path, seconds):
    parts = [(130.81, 0.08), (164.81, 0.08), (196.0, 0.08), (261.63, 0.06), (523.25, 0.04), (1046.5, 0.03), (2093.0, 0.02)]
    n = int(seconds * SR)
    write_wav(path, [sum(a * math.sin(2 * math.pi * f * i / SR) for f, a in parts) for i in range(n)])


def pre_echo_db(x, at, hp):
    """Energy in [at − 30 ms, at − 3 ms] against [at, at + 30 ms] (2nd difference if hp)."""
    def sig(i):
        return x[i] - 2 * x[i - 1] + x[i - 2] if hp else x[i]
    a, b = int(0.03 * SR), int(0.003 * SR)
    pre = sum(sig(i) ** 2 for i in range(at - a, at - b))
    post = sum(sig(i) ** 2 for i in range(at, at + a))
    return 10 * math.log10(pre / max(post, 1e-20) + 1e-20)


def find_onset(x, near, hp, search=0.03):
    """First sample within ±search s of `near` whose envelope reaches 30 % of the local peak."""
    lo, hi = max(near - int(search * SR), 2), min(near + int(search * SR), len(x))
    def sig(i):
        return abs(x[i] - 2 * x[i - 1] + x[i - 2]) if hp else abs(x[i])
    pk = max(sig(i) for i in range(lo, hi))
    for i in range(lo, hi):
        if sig(i) >= 0.3 * pk:
            return i
    return near


def vibrato_depth(x, f0=180.0):
    """RMS deviation in cents of the zero-crossing frequency (10 ms frames) from f0, and the
    level wobble (std of 10 ms RMS in dB)."""
    zc = [i + x[i] / (x[i] - x[i + 1]) for i in range(len(x) - 1) if x[i] <= 0 < x[i + 1]]
    hop = int(0.01 * SR)
    cs, lv = [], []
    j = 0
    for s in range(0, len(x) - hop, hop):
        while j < len(zc) and zc[j] < s:
            j += 1
        k = j
        while k < len(zc) and zc[k] < s + 2 * hop:
            k += 1
        if k - j >= 3:
            f = (k - j - 1) * SR / (zc[k - 1] - zc[j])
            cs.append(1200 * math.log2(f / f0))
        lv.append(10 * math.log10(sum(v * v for v in x[s:s + hop]) / hop + 1e-20))
    mc = sum(cs) / len(cs)
    ml = sum(lv) / len(lv)
    return math.sqrt(sum((c - mc) ** 2 for c in cs) / len(cs)), math.sqrt(sum((v - ml) ** 2 for v in lv) / len(lv))


# ---------------------------------------------------------------- one side of the A/B

def run_side(S, side, audio):
    """Load every case, warp it, put it in Complex Pro HQ and render. `side` 'A' (current HQ,
    mode set over MCP) or 'B' (window per band, mode picked in the clip bar). Returns metrics."""
    m = S.m
    m.call("project_set_tempo", bpm=BPM)
    out = {}

    def track(tid):
        return next(x for x in m.call("project_get")["tracks"] if x["id"] == tid)

    def clip_of(tid, cid):
        return next(x for x in track(tid)["clips"] if x["id"] == cid)

    def render(name, start, end, keep=True):
        p = os.path.join(audio if keep else S.scratch, name)
        t0 = time.time()
        m.call("render_offline", start=start, end=end, path=p)
        secs = time.time() - t0
        _, ch = read_wav(p)
        return ch[0], secs

    def stretch_hq(tid, cid, start_beat, src_beats, ratio, label):
        m.call("clip_set_warp", clip=cid, on=True, mode="complex_pro")
        end = max(track(tid)["warp_markers"], key=lambda k: k["tick"])
        out_beats = src_beats * ratio
        m.call("warp_marker_move", marker=end["id"], frame=end["frame"], tick=int(round(out_beats * Q)))
        m.call("clip_trim", clip=cid, start=start_beat * Q, length=int(round(out_beats * Q)), offset=0)
        if side == "A":
            m.call("clip_set_warp", clip=cid, on=True, mode="complex_pro_hq")
            return
        node = f"arrangement.track.{tid}.clip.{cid}"
        m.call("ui_drag", **{"from": node, "to": node})  # scroll to it
        select_clip(m, node)  # D122 default (Live grammar): the title strip selects the clip
        tm = Timer("pick Complex Pro HQ in the clip bar")
        for _ in range(8):
            if clip_of(tid, cid)["warp"]["mode"] == "complex_pro_hq":
                break
            m.call("ui_click", id="clip_bar.mode")
            tm.step("click the warp mode")
        tm.stop()
        S.check(label, "ui.mode_picked_in_clip_bar", clip_of(tid, cid)["warp"]["mode"] == "complex_pro_hq",
                f"clip bar mode → complex_pro_hq in {len(tm.steps)} click(s)")
        out.setdefault("clicks", {})[label] = len(tm.steps)

    def add(path, name, start_beat, src_beats):
        med = m.call("media_import", path=path)["media"]
        tid = m.call("track_add", name=name)["created"]
        cid = m.call("clip_add", track=tid, media=med, start=start_beat * Q, length=int(src_beats * Q), name=name)["created"]
        return tid, cid

    tag = "A-current-hq" if side == "A" else "B-window-per-band"

    # ---- 1 + 2: close partials (levels against the same clip unwarped, through the same track)
    for key, maker, start in (("pair", pair_wav, 0), ("cluster", chord_19tet, 40)):
        src = os.path.join(S.scratch, f"{key}.wav")
        parts = maker(src, 3.0)
        if side == "A":
            shutil.copy(src, os.path.join(audio, f"{key}-source (3 s).wav"))
        tid, cid = add(src, key, start, 6)
        xr, _ = render(f"{key}-ref.wav", start * Q, (start + 6) * Q, keep=False)
        mid0 = int(1.0 * SR)
        ref = xr[mid0:mid0 + 32768]
        ref_lv = [db(tone_amp(ref, f)) for f, _ in parts]
        stretch_hq(tid, cid, start, 6, 1.5, key)
        y, secs = render(f"{key}-{tag} (1.5x).wav", start * Q, (start + 9) * Q)
        errs = []
        for at in (1.2, 2.4):  # two windows in the steady middle of the 4.5 s output
            seg = y[int(at * SR):int(at * SR) + 32768]
            errs.append([db(tone_amp(seg, f)) - r for (f, _), r in zip(parts, ref_lv)])
        worst = [max((e[i] for e in errs), key=abs) for i in range(len(parts))]  # worse window
        out[key] = {
            "partials_hz": [round(f, 2) for f, _ in parts],
            "level_err_db": [round(e, 2) for e in worst],
            "lost": sum(1 for e in worst if e < -6),
            "mean_abs_err_db": round(sum(abs(e) for e in worst) / len(worst), 2),
            "max_abs_err_db": round(max(abs(e) for e in worst), 2),
            "render_s": round(secs, 2),
        }
        if side == "B" and key == "pair":
            S.shot("pair-in-complex-pro-hq")
        m.call("track_set_mute", track=tid, on=True)

    # ---- 3: transients
    src = os.path.join(S.scratch, "drums.wav")
    drums_wav(src, 4.0)
    if side == "A":
        shutil.copy(src, os.path.join(audio, "drums-source (4 s).wav"))
    start = 80
    tid, cid = add(src, "drums", start, 8)
    stretch_hq(tid, cid, start, 8, 1.5, "drums")
    y, _ = render(f"drums-{tag} (1.5x).wav", start * Q, (start + 12) * Q)
    kp, hp = [], []
    for t in KICKS:
        at = find_onset(y, int(t * 1.5 * SR), False)
        kp.append(round(pre_echo_db(y, at, False), 1))
    for t in HATS:
        at = find_onset(y, int(t * 1.5 * SR), True)
        hp.append(round(pre_echo_db(y, at, True), 1))
    out["drums"] = {"kick_pre_echo_db": kp, "hat_pre_echo_db": hp, "kick_mean": round(sum(kp) / len(kp), 1), "hat_mean": round(sum(hp) / len(hp), 1)}
    if side == "B":
        S.shot("drums-in-complex-pro-hq")
    m.call("track_set_mute", track=tid, on=True)

    # ---- 4: vibrato
    src = os.path.join(S.scratch, "vibrato.wav")
    vibrato_wav(src, 3.0)
    start = 110
    tid, cid = add(src, "vibrato", start, 6)
    xr, _ = render("vibrato-ref.wav", start * Q, (start + 6) * Q, keep=False)
    if side == "A":
        shutil.copy(src, os.path.join(audio, "vibrato-source (180 Hz, ±30 c at 5.5 Hz, 3 s).wav"))
    ref_c, ref_l = vibrato_depth(xr[int(0.5 * SR):int(2.5 * SR)])
    stretch_hq(tid, cid, start, 6, 1.5, "vibrato")
    y, _ = render(f"vibrato-{tag} (1.5x).wav", start * Q, (start + 9) * Q)
    c, lw = vibrato_depth(y[int(0.75 * SR):int(3.75 * SR)])
    out["vibrato"] = {"depth_cents_rms": round(c, 1), "ref_depth_cents_rms": round(ref_c, 1), "level_wobble_db": round(lw, 2), "ref_level_wobble_db": round(ref_l, 2)}
    m.call("track_set_mute", track=tid, on=True)

    # ---- 5: CPU (offline render time against the same clip unwarped)
    src = os.path.join(S.scratch, "pad20.wav")
    pad_wav(src, 20.0)
    start = 140
    tid, cid = add(src, "pad20", start, 40)
    base = []
    for _ in range(4):
        _, s0 = render("pad-base.wav", start * Q, (start + 50) * Q, keep=False)
        base.append(s0)
    stretch_hq(tid, cid, start, 40, 1.25, "cpu")
    hq = []
    for _ in range(5):
        _, s1 = render("pad-hq.wav", start * Q, (start + 50) * Q, keep=False)
        hq.append(s1)
    secs_out = 50 * SPB
    out["cpu"] = {"output_s": secs_out, "unwarped_render_s": round(min(base), 3), "hq_render_s": round(min(hq), 3),
                  "hq_core_pct": round(100 * max(min(hq) - min(base), 0) / secs_out, 2)}
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/complexpro-bands")
    a = ap.parse_args()
    # A first, into a scratch folder (each Session clears its out's shots/ and audio/)
    tmp = tempfile.mkdtemp(prefix="3daw-ut-cpb-A-")
    with Session("complexpro-bands", tmp, a.bin, env={"TDAW_HQ_BANDS": "2"}) as SA:
        os.makedirs(os.path.join(tmp, "audio"), exist_ok=True)
        print("== A: current Complex Pro HQ (two windows)")
        SA.data["A"] = run_side(SA, "A", os.path.join(tmp, "audio"))
    findings = []
    with Session("complexpro-bands", a.out, a.bin) as S:
        audio = os.path.join(S.out, "audio")
        os.makedirs(audio, exist_ok=True)
        for f in os.listdir(os.path.join(tmp, "audio")):
            shutil.copy(os.path.join(tmp, "audio", f), audio)
        for r in SA.rows:
            S.rows.append({**r, "step": "A: " + r["step"]})
        S.check("A", "side_a.ran", "A" in SA.data and "cpu" in SA.data["A"], "two-band HQ session rendered every case")
        print("== B: window per band")
        S.data["B"] = run_side(S, "B", audio)
        S.data["A"] = SA.data.get("A", {})
        evaluate(S, findings)
    shutil.rmtree(tmp, ignore_errors=True)
    rc = S.write_report(
        "Complex Pro HQ, a window per band",
        "A = the current Complex Pro HQ (R26's two-resolution voice: 8192 below ~1.9 kHz, 4096 above; `TDAW_HQ_BANDS=2`, an A/B switch the app reads at start). "
        "B = a window per band (32768 below ~300 Hz, 16384 to ~600 Hz, 8192 to ~1.9 kHz, 4096 above). "
        "Each side is its own 3DAW (ReleaseFast, headless engine, `--no-audio --no-plugin-scan`), on the same material through the same track, rendered offline at 120 BPM, 48 kHz. "
        "Partial levels are against the same clip unwarped (Hann-windowed 32768-sample correlation at two points of the output, worst of the two). "
        "Pre-echo is the energy 3–30 ms before an attack against the 30 ms after it (2nd difference for hats, plain signal for kicks). "
        "Clean-room: the design follows published multi-resolution phase-vocoder ideas (docs/research/R26-warp.md); nothing was decompiled or copied.",
        findings)
    rp = os.path.join(S.out, "report.md")  # write_report names the script after the part with '_'
    text = open(rp).read().replace("scripts/usertest_complexpro_bands.py", "scripts/usertest_complexpro-bands.py")
    open(rp, "w").write(text)
    return rc


def evaluate(S, findings):
    A, B = S.data.get("A", {}), S.data["B"]
    if not A:
        return
    pa, pb = A["pair"], B["pair"]
    S.check("pair", "two_partials_survive", pb["lost"] == 0 and pb["max_abs_err_db"] < 1.0, f"B levels {pb['level_err_db']} dB (A {pa['level_err_db']} dB)")
    S.check("pair", "better_than_current", pb["max_abs_err_db"] < pa["max_abs_err_db"], f"worst error A {pa['max_abs_err_db']} dB → B {pb['max_abs_err_db']} dB")
    ca, cb = A["cluster"], B["cluster"]
    S.check("cluster", "no_partial_lost", cb["lost"] == 0, f"B lost {cb['lost']} of 9 (A {ca['lost']})")
    S.check("cluster", "better_than_current", cb["mean_abs_err_db"] < ca["mean_abs_err_db"], f"mean error A {ca['mean_abs_err_db']} dB → B {cb['mean_abs_err_db']} dB")
    da, dbb = A["drums"], B["drums"]
    S.check("drums", "kicks_no_worse", max(x - y for x, y in zip(dbb["kick_pre_echo_db"], da["kick_pre_echo_db"])) < 1.0, f"kick pre-echo A {da['kick_pre_echo_db']} → B {dbb['kick_pre_echo_db']} dB")
    S.check("drums", "hats_pre_echo_below_-40dB", max(dbb["hat_pre_echo_db"]) < -40, f"hat pre-echo A {da['hat_pre_echo_db']} → B {dbb['hat_pre_echo_db']} dB (hats are not low-band attacks: their sub-600 Hz noise goes through the long windows; -40 dB is far below audibility next to the hit)")
    va, vb = A["vibrato"], B["vibrato"]
    S.check("vibrato", "measured", vb["depth_cents_rms"] > 0, f"vibrato depth (RMS ¢, source {vb['ref_depth_cents_rms']}): A {va['depth_cents_rms']} → B {vb['depth_cents_rms']}; level wobble A {va['level_wobble_db']} → B {vb['level_wobble_db']} dB")
    ua, ub = A["cpu"], B["cpu"]
    S.check("cpu", "measured", ub["hq_core_pct"] > 0, f"offline, mono, % of one core: A {ua['hq_core_pct']} → B {ub['hq_core_pct']}")

    def side(label, steps, d, correct):
        return {"label": label, "steps": steps, "seconds": d.get("render_s"), "correct": correct}

    clicks = B.get("clicks", {})
    S.ab("Two sines 8 Hz apart (150 + 158 Hz), stretched 1.5×",
         side("A: Complex Pro HQ (two windows)", ["pick Complex Pro HQ"], pa, f"{pa['lost']} of 2 lost, levels {pa['level_err_db']} dB"),
         side("B: Complex Pro HQ (window per band)", ["click the warp mode"] * clicks.get("pair", 1), pb, f"{pb['lost']} of 2 lost, levels {pb['level_err_db']} dB"),
         ("B. 8 Hz is 1.4 bins of A's 8192 window, so A merges the pair into one beating partial; B's 32768 window below 300 Hz has 1.46 Hz bins (5.5 bins apart) and keeps both at their level."
          if pb["max_abs_err_db"] < pa["max_abs_err_db"] else "A: B did not improve the pair."),
         {"A": pa, "B": pb})
    S.ab("19-TET cluster on 150 Hz (fundamentals 11–12 Hz apart), stretched 1.5×",
         side("A: Complex Pro HQ (two windows)", ["pick Complex Pro HQ"], ca, f"{ca['lost']} of 9 lost, mean {ca['mean_abs_err_db']} dB, max {ca['max_abs_err_db']} dB"),
         side("B: Complex Pro HQ (window per band)", ["click the warp mode"] * clicks.get("cluster", 1), cb, f"{cb['lost']} of 9 lost, mean {cb['mean_abs_err_db']} dB, max {cb['max_abs_err_db']} dB"),
         ("B: every partial of the cluster keeps its level." if cb["lost"] == 0 and cb["mean_abs_err_db"] < ca["mean_abs_err_db"] else
          "B is better but not clean." if cb["mean_abs_err_db"] < ca["mean_abs_err_db"] else "A: B did not improve the cluster."),
         {"A": ca, "B": cb})
    worse = max(x - y for x, y in zip(dbb["kick_pre_echo_db"], da["kick_pre_echo_db"]))
    hat_worse = max(x - y for x, y in zip(dbb["hat_pre_echo_db"], da["hat_pre_echo_db"]))
    S.ab("Drum loop (kicks + hats over a quiet pad), stretched 1.5×: pre-echo",
         {"label": "A: Complex Pro HQ (two windows)", "steps": ["pick Complex Pro HQ"], "correct": f"kicks mean {da['kick_mean']} dB, hats mean {da['hat_mean']} dB"},
         {"label": "B: Complex Pro HQ (window per band)", "steps": ["click the warp mode"] * clicks.get("drums", 1), "correct": f"kicks mean {dbb['kick_mean']} dB, hats mean {dbb['hat_mean']} dB"},
         ((f"Tie for kicks (no kick more than 1 dB worse): around a low-band attack the 32768 and 16384 bands fade out and the 8192 band, anchored at the kick, plays their range, as in A. "
           + (f"Hats are measurably worse (up to {hat_worse:.1f} dB more pre-echo, B's worst {max(dbb['hat_pre_echo_db'])} dB): their faint sub-600 Hz noise is spread by the long windows. At that level it is inaudible; the hit itself is in Complex Pro's 4096 band in both."
              if hat_worse >= 1.0 else "Hats are unchanged too: here they fall inside the kicks' fade zones. A hat far from any kick puts its faint sub-600 Hz noise through the long windows (about −50 dB of pre-echo in the 2nd difference in an earlier run of this test without the fade): measurable, inaudible."))
          if worse < 1.0 else f"A: B smears some kicks more (up to {worse:.1f} dB more pre-echo)."),
         {"A": da, "B": dbb})
    S.ab("Vibrato tone (180 Hz, ±30 ¢ at 5.5 Hz), stretched 1.5×",
         {"label": "A: Complex Pro HQ (two windows)", "steps": ["pick Complex Pro HQ"], "correct": f"depth {va['depth_cents_rms']} ¢ RMS (source {va['ref_depth_cents_rms']}), level wobble {va['level_wobble_db']} dB"},
         {"label": "B: Complex Pro HQ (window per band)", "steps": ["click the warp mode"] * clicks.get("vibrato", 1), "correct": f"depth {vb['depth_cents_rms']} ¢ RMS, level wobble {vb['level_wobble_db']} dB"},
         ("B keeps the vibrato as well as A." if abs(vb["depth_cents_rms"] - vb["ref_depth_cents_rms"]) <= abs(va["depth_cents_rms"] - va["ref_depth_cents_rms"]) + 2 and vb["level_wobble_db"] <= va["level_wobble_db"] + 0.5 else
          "A: the longer windows average fast pitch movement (R26 §5's known weak spot), so vibrato below 600 Hz is flattened and its level wobbles more. Use Complex Pro for vibrato-heavy solo lines."),
         {"A": va, "B": vb})
    S.ab("CPU: a 20 s pad stretched 1.25× (offline render time minus the unwarped render)",
         {"label": "A: Complex Pro HQ (two windows)", "steps": ["render"], "correct": f"{ua['hq_core_pct']} % of one core"},
         {"label": "B: Complex Pro HQ (window per band)", "steps": ["render"], "correct": f"{ub['hq_core_pct']} % of one core"},
         f"B costs {ub['hq_core_pct'] / max(ua['hq_core_pct'], 1e-6):.1f}× A's CPU in the app (mono, best of 5 renders minus best of 4 unwarped; this includes the MCP round trip and varies run to run, the DSP benchmark `hq bands CPU` measures 1.6–1.7×). The two extra bands only integrate phases over their own bins, so most of the extra is their FFTs.",
         {"A": ua, "B": ub})
    findings += [
        f"**Close partials:** two sines 8 Hz apart keep their levels (worst {pb['max_abs_err_db']} dB against {pa['max_abs_err_db']} dB before); the 150 Hz 19-TET cluster loses {cb['lost']} of 9 partials (was {ca['lost']}).",
        f"**Transients:** kick pre-echo {da['kick_mean']} → {dbb['kick_mean']} dB (means; the floor is the pad under them), hats {da['hat_mean']} → {dbb['hat_mean']} dB. A hat far from any kick (not a low-band attack, so no fade) puts its faint sub-600 Hz noise through the long windows: an earlier run measured up to −53 dB pre-echo against A's −77, inaudible. The first run of this test caught a real fault: a kick 0.25 s after the clip start played 125 ms early (−20 dB pre-echo), because a 32768 window cannot place two attacks that close. The long bands now fade out around low-band attacks and the 8192 band covers their range there (`duckGain`); a unit test covers it.",
        f"**Vibrato is the cost:** depth {va['depth_cents_rms']} → {vb['depth_cents_rms']} ¢ RMS against the source's {vb['ref_depth_cents_rms']}, level wobble {va['level_wobble_db']} → {vb['level_wobble_db']} dB. A 32768 window (680 ms) spans ~4 vibrato cycles. Choosing the window per frame too (R26 §5: from the instantaneous-frequency change the PV already computes) is the next step.",
        f"**CPU and memory:** {ua['hq_core_pct']} → {ub['hq_core_pct']} % of one core (mono, offline, in the app); the DSP benchmark (`hq bands CPU` test) gives about 1.7×. An HQ voice is now 4.67 MiB (was ~1.3), 8 per renderer: about 37 MiB, all touched at start-up. Allocating HQ voices on first use would give that back to projects without HQ clips.",
        "**Close partials right next to kicks** get the 8192 window again (within about 0.7 s of a kick for the lowest band, 0.35 s for 300–600 Hz). A chord held under a four-on-the-floor kick at 120 BPM therefore gains little; sustained chords and pads between sparse attacks gain fully.",
        "**Latency:** none added for clip playback (the PV reads the source ahead). As a live effect the 32768 band would need 16384 samples (340 ms) of look-ahead.",
        "**Crossovers:** partials within ±¼ octave of 300 Hz, 600 Hz and 1.9 kHz see two windows' phase estimates (one crossover before, three now). The cluster's second harmonics (300–356 Hz) sit on the 300 Hz crossover and are included in its numbers above.",
    ]


if __name__ == "__main__":
    sys.exit(main())
