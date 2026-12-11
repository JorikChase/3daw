#!/usr/bin/env python3
"""Beats warp mode quality: user test and A/B over MCP -> docs/tests/beats-quality/{report.md,
results.json, shots/, audio/}.

Jorik on the spoken-line demo: "beats doesnt sound too nice". This test renders the same
material through the pre-fix Beats (A, `TDAW_BEATS_LEGACY=1`, an A/B switch the app reads at
start), the new Beats (B) and Complex Pro (reference, rendered in B's session):

  1. two spoken lines (the "Warp on voice" demo's macOS `say` voices, Sam and Dan), and
  2. a synthesized drum loop (kick, snare, closed hats on 8ths; no downloads),

each warped to 0.75x, 1.5x and 2x its length. Measured per render, against the source:

  - clicks at slice joins: the largest |2nd difference| within ±1 ms of each join over the larger
    of the source's own attack there and what the output was already playing 2-6 ms before (dB;
    > 6 dB counts as a click), and clicks anywhere (1 ms windows whose |2nd difference| peak is
    4x both neighbourhoods', so an attack, which keeps its HF after it, is not one);
  - gaps: share of 10 ms frames 40 dB below the source's RMS, against the source's own share;
  - slice timing: the source just after each onset (4.5-9.5 ms, past the previous slice's tail)
    found in the output by correlation within ±10 ms of where the map puts it (in place: r > 0.9
    within ±1 ms), and re-attacks: onsets the engine's detector (ported) finds in the output
    beyond the source's (doubling, or loop swells);
  - level: output RMS against the source's (dB).

B also exercises the new controls in the UI: Transient Loop Mode and Preserve picked with
clicks in the clip bar, Transient Envelope with its - button, the Clip View's Sample box.

Build first: `zig build -Doptimize=ReleaseFast`.

    python3 -I scripts/usertest_beats.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, random, shutil, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, select_clip  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav  # noqa: E402

SR = 48000
BPM = 120
SPB = 60 / BPM
DEMO = os.path.expanduser("~/Desktop/code/3DAW-demos/Warp on voice.3daw/media")
RATIOS = (0.75, 1.5, 2.0)


# ---------------------------------------------------------------- material

def drums_wav(path, beats=8):
    """Kick on 1 and 3, snare on 2 and 4, closed hats on every 8th (as `dsp.beats` tests)."""
    n = beats * SR // 2
    x = [0.0] * n
    rnd = random.Random(7)
    spb = SR // 2

    def fade(i, m):
        return 1.0 if i + 240 < m else (m - i) / 240

    for e in range(beats * 2):
        at = e * spb // 2
        beat = e // 2
        if e % 2 == 0 and beat % 2 == 0:
            m = min(19200, n - at)
            ph = 0.0
            for i in range(m):
                u = i / SR
                ph += 2 * math.pi * (45 + 110 * math.exp(-u / 0.03)) / SR
                x[at + i] += 0.8 * math.exp(-u / 0.08) * math.sin(ph) * fade(i, m)
        if e % 2 == 0 and beat % 2 == 1:
            m = min(9600, n - at)
            for i in range(m):
                u = i / SR
                x[at + i] += (0.45 * math.exp(-u / 0.05) * (rnd.random() * 2 - 1) + 0.3 * math.exp(-u / 0.08) * math.sin(2 * math.pi * 190 * u)) * fade(i, m)
        prev = 0.0
        for i in range(min(2400, n - at)):
            nz = rnd.random() * 2 - 1
            x[at + i] += 0.18 * (nz - prev) * math.exp(-i / 300)
            prev = nz
    write_wav(path, x)
    return x


# ---------------------------------------------------------------- measurements (stdlib only)

def detect_onsets(x, rate=SR):
    """`dsp.stretch.detectOnsets` ported (6 dB rise of first-difference energy, 256-frame blocks,
    50 ms apart, refined to the rise, 0.5 ms pre-roll)."""
    block = 256
    nb = len(x) // block
    out = [0.0]
    if nb < 8:
        return out
    le = []
    for b in range(nb):
        e = 0.0
        prev = 0.0 if b == 0 else x[b * block - 1]
        for i in range(b * block, (b + 1) * block):
            d = x[i] - prev
            prev = x[i]
            e += d * d
        le.append(10 * math.log10(e / block + 1e-12))
    min_gap = max(1, int(0.05 * rate / block))
    last = 0
    for b in range(4, nb):
        avg = sum(le[b - 4:b]) / 4
        if le[b] - avg < 6 or le[b] < -60:
            continue
        if b + 1 < nb and le[b + 1] > le[b] + 3:
            continue
        if len(out) > 1 and b - last < min_gap:
            continue
        a0, a1 = (b - 1) * block, (b + 1) * block
        mx = max(abs(x[i] - x[i - 1]) for i in range(a0 + 1, a1))
        at = b * block
        for i in range(a0 + 1, a1):
            if abs(x[i] - x[i - 1]) >= 0.3 * mx:
                at = i - 1
                break
        at_pre = max(at - round(0.0005 * rate), 0)
        if at_pre <= out[-1]:
            continue
        out.append(float(at_pre))
        last = b
    return out


def rms(x):
    return math.sqrt(sum(v * v for v in x) / max(1, len(x)))


def db(v):
    return 20 * math.log10(max(v, 1e-12))


def d2(z, i):
    return abs(z[i] - 2 * z[i - 1] + z[i - 2])


def clicks_anywhere(y):
    """Discontinuities: 1 ms windows whose peak |2nd difference| is 4x both neighbourhoods'
    (1-4 ms before and after; an attack has HF after it too, a click does not) and > 0.003."""
    w = 48
    d = [0.0, 0.0] + [d2(y, i) for i in range(2, len(y))]
    mx = [max(d[i:i + w]) for i in range(0, len(d) - w, w)]
    return sum(1 for k in range(4, len(mx) - 4) if mx[k] > 4 * max(max(mx[k - 4:k - 1]), max(mx[k + 2:k + 5])) and mx[k] > 3e-3)


def lp(z, i0, n):
    """z[i0 : i0 + n] through a [1 2 3 2 1]/9 low-pass: a slice that starts a fraction of a
    sample off the grid still correlates (hats are broadband noise)."""
    return [(z[i - 2] + 2 * z[i - 1] + 3 * z[i] + 2 * z[i + 1] + z[i + 2]) / 9 for i in range(i0, i0 + n)]


def slice_timing(y, x, ratio, on):
    """Where each slice's start landed: the source 4.5-9.5 ms after the onset (past the previous
    slice's 4 ms tail) against the output within ±10 ms of where the map puts it; the best lag
    (normalised correlation, both low-passed). In place = correlation > 0.9 within ±1 ms."""
    a, n = 216, 240
    lags, inplace, total = [], 0, 0
    for o in on[1:]:
        oi, j = int(o), int(round(o * ratio))
        if oi + a + n >= len(x) or j + a + n + 480 >= len(y) or j < 600:
            continue
        seg = lp(x, oi + a, n)
        es = math.sqrt(sum(v * v for v in seg))
        if es < 1e-3:
            continue  # silence after the onset: nothing to place
        total += 1

        def corr(L):
            w = lp(y, j + a + L, n)
            ew = math.sqrt(sum(v * v for v in w))
            return sum(p * q for p, q in zip(seg, w)) / (es * ew + 1e-12)

        best = max(range(-480, 481, 4), key=corr)
        best = max(range(best - 4, best + 5), key=corr)
        if corr(best) > 0.9 and abs(best) <= 48:
            inplace += 1
            lags.append(abs(best) / SR * 1000)
    return {"slices": total, "in_place": inplace, "mean_lag_ms": round(sum(lags) / len(lags), 3) if lags else None}


def measure(y, x, ratio, on):
    """Everything above for render `y` of source `x` stretched by `ratio` (slices at `on`)."""
    joins = []
    for o in on[1:]:
        j, oi = int(round(o * ratio)), int(o)
        if j < 400 or j + 60 >= len(y) or oi < 60 or oi + 60 >= len(x):
            continue
        near = max(d2(y, i) for i in range(j - 48, j + 48))
        attack = max(d2(x, i) for i in range(oi - 48, oi + 48))  # the source's own attack
        before = max(d2(y, i) for i in range(j - 288, j - 96))  # what was already playing
        joins.append(db(near / max(attack, before, 2e-3)))
    rx = rms(x)
    hop = SR // 100

    def silent(z):
        fr = [rms(z[i:i + hop]) for i in range(0, len(z) - hop, hop)]
        return 100 * sum(1 for f in fr if f < rx * 0.01) / max(1, len(fr))

    got = detect_onsets(y)
    want = [o * ratio for o in on[1:]]
    errs, used = [], set()
    for w in want:
        best = min(range(len(got)), key=lambda k: abs(got[k] - w))
        if abs(got[best] - w) <= 0.01 * SR and best not in used:
            used.add(best)
            errs.append(abs(got[best] - w) / SR * 1000)
    return {
        "join_click_db": {"worst": round(max(joins), 1) if joins else None, "over_6db": sum(1 for c in joins if c > 6), "joins": len(joins)},
        "clicks_anywhere": clicks_anywhere(y),
        "silent_pct": round(silent(y), 1), "source_silent_pct": round(silent(x), 1),
        "slice_timing": slice_timing(y, x, ratio, on),
        "detected_onsets": {"expected": len(want), "matched": len(errs), "extra": len(got) - 1 - len(errs)},
        "level_db": round(db(rms(y) / rx), 2),
    }


# ---------------------------------------------------------------- one session

def run_side(S, side, audio, sources):
    """side 'A' (pre-fix Beats) or 'B' (new Beats + Complex Pro + the UI controls)."""
    m = S.m
    m.call("project_set_tempo", bpm=BPM)
    out = {}

    def track(tid):
        return next(t for t in m.call("project_get")["tracks"] if t["id"] == tid)

    def clip_of(tid, cid):
        return next(c for c in track(tid)["clips"] if c["id"] == cid)

    def place(name, path, src_beats, ratio, mode):
        """A clip of `path` warped to `ratio` × its length in `mode`; returns (tid, cid, start)."""
        start = 0  # each clip alone: its track is removed after its render
        out_beats = src_beats * ratio
        med = m.call("media_import", path=path)["media"]
        tid = m.call("track_add", name=name)["created"]
        cid = m.call("clip_add", track=tid, media=med, start=start * Q, length=int(round(src_beats * Q)), name=name)["created"]
        m.call("clip_set_warp", clip=cid, on=True, mode=mode)
        end = max(track(tid)["warp_markers"], key=lambda k: k["tick"])
        m.call("warp_marker_move", marker=end["id"], frame=end["frame"], tick=int(round(out_beats * Q)))
        m.call("clip_trim", clip=cid, start=start * Q, length=int(round(out_beats * Q)), offset=0)
        return tid, cid, start

    def render(tid, start, ratio, src_beats, fname):
        p = os.path.join(S.scratch, "r.wav")
        m.call("render_offline", start=start * Q, end=int((start + src_beats * ratio) * Q), path=p)
        _, ch = read_wav(p)
        y = list(ch[0])
        write_wav(os.path.join(audio, fname), y)  # 16-bit mono copy for the report
        m.call("track_remove", track=tid)
        return y

    variants = [("old-beats", "beats")] if side == "A" else [("new-beats", "beats"), ("complex-pro", "complex_pro")]
    for key, (x, on, path, src_beats) in sources.items():
        for ratio in RATIOS:
            for tag, mode in variants:
                tid, cid, start = place(f"{key} {ratio}x {tag}", path, src_beats, ratio, mode)
                y = render(tid, start, ratio, src_beats, f"{key}-{ratio}x-{tag}.wav")
                out[f"{key}/{ratio}/{tag}"] = measure(y, x, ratio, on)
                print(f"  {key} {ratio}x {tag}: {out[f'{key}/{ratio}/{tag}']}")
    if side == "A":
        return out

    # ---- the new controls, used the way a user would: clip bar clicks
    def select(tid, cid):
        S.flush()
        select_clip(m, f"arrangement.track.{tid}.clip.{cid}")

    def pick(tid, cid, ui_id, field, want, label):
        tm = Timer(label)
        for _ in range(8):
            if clip_of(tid, cid)["warp"][field] == want:
                break
            m.call("ui_click", id=ui_id)
            tm.step(f"click {ui_id}")
        tm.stop()
        ok = clip_of(tid, cid)["warp"][field] == want
        S.check(label, f"ui.{field}_picked_in_clip_bar", ok, f"{field} → {want} in {len(tm.steps)} click(s)")
        return tm

    ui = {}
    x, on, path, sb = sources["sam"]
    for want in ("off", "forward"):
        tid, cid, start = place(f"sam 1.5x loop {want}", path, sb, 1.5, "beats")
        select(tid, cid)
        ui[f"tloop-{want}"] = pick(tid, cid, "clip_bar.tloop", "transient_loop", want, f"sam 1.5x: Transient Loop {want}").as_dict("")
        if want == "forward":
            S.shot("clip-bar-beats-controls")
        y = render(tid, start, 1.5, sb, f"sam-1.5x-new-beats-loop-{want}.wav")
        out[f"sam/1.5/new-beats-loop-{want}"] = measure(y, x, 1.5, on)
    # Transient Envelope 50: five clicks on the clip bar's "-"
    tid, cid, start = place("sam 1.5x env 50", path, sb, 1.5, "beats")
    select(tid, cid)
    tm = Timer("sam 1.5x: Transient Envelope 50")
    for _ in range(5):
        time.sleep(0.7)  # apart, so two clicks are not a double-click (that resets to 100)
        m.call("ui_click", id="clip_bar.tenv_down")
        tm.step("click clip_bar.tenv_down")
    tm.stop()
    env = clip_of(tid, cid)["warp"]["transient_env"]
    S.check("sam 1.5x: Transient Envelope 50", "ui.envelope_stepped", abs(env - 50) < 1e-3, f"transient_env = {env} after 5 clicks on -")
    y = render(tid, start, 1.5, sb, "sam-1.5x-new-beats-env-50.wav")
    out["sam/1.5/new-beats-env-50"] = measure(y, x, 1.5, on)
    # Preserve 1/16 on the drum loop: at 1.5x its hits fall every 3/4 beat, on the 1/16 grid
    x, on, path, sb = sources["drums"]
    tid, cid, start = place("drums 1.5x 1/16", path, sb, 1.5, "beats")
    select(tid, cid)
    ui["preserve-sixteenth"] = pick(tid, cid, "clip_bar.preserve", "preserve", "sixteenth", "drums 1.5x: Preserve 1/16").as_dict("")
    # the Clip View's Sample box shows the same controls
    m.call("ui_click", id="clip_bar.open")
    S.flush()
    tree = S.tree()
    S.check("clip view", "sample_box.beats_rows", all(i in tree for i in ("clip_bar.preserve", "clip_bar.tloop")) and any(i.endswith(".tenv") for i in tree),
            "Preserve, Transient Loop Mode and Transient Envelope in the Sample box")
    S.shot("clip-view-sample-box-beats")
    y = render(tid, start, 1.5, sb, "drums-1.5x-new-beats-preserve-sixteenth.wav")
    hits = [float(k * SR // 4) for k in range(len(x) * 4 // SR)]  # the source's 8ths (slice starts on the grid)
    out["drums/1.5/new-beats-preserve-sixteenth"] = measure(y, x, 1.5, hits)
    out["ui"] = ui
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/beats-quality")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="3daw-ut-beats-")
    src_dir = os.path.join(tmp, "src")
    os.makedirs(src_dir)
    sources = {}
    for key, fn in (("sam", "0001-sam.wav"), ("dan", "0002-dan.wav")):
        p = os.path.join(src_dir, f"{key}.wav")
        shutil.copy(os.path.join(DEMO, fn), p)  # the demo is read-only: work on a copy
        _, ch = read_wav(p)
        x = list(ch[0])
        sources[key] = (x, detect_onsets(x), p, len(x) / SR / SPB)
    p = os.path.join(src_dir, "drums.wav")
    drums_wav(p)
    _, ch = read_wav(p)  # measure against the 16-bit file the app reads
    x = list(ch[0])
    sources["drums"] = (x, detect_onsets(x), p, 8)

    audio_a = os.path.join(tmp, "audio")
    os.makedirs(audio_a)
    with Session("beats", os.path.join(tmp, "A"), a.bin, env={"TDAW_BEATS_LEGACY": "1"}) as SA:
        print("== A: pre-fix Beats")
        SA.data["A"] = run_side(SA, "A", audio_a, sources)
    findings = []
    with Session("beats", a.out, a.bin) as S:
        audio = os.path.join(S.out, "audio")
        os.makedirs(audio, exist_ok=True)
        for f in os.listdir(audio_a):
            shutil.copy(os.path.join(audio_a, f), audio)
        for key in sources:
            shutil.copy(sources[key][2], os.path.join(audio, f"{key}-source.wav"))
        for r in SA.rows:
            S.rows.append({**r, "step": "A: " + r["step"]})
        S.check("A", "side_a.ran", len(SA.data.get("A", {})) == 9, "pre-fix Beats session rendered all 9 cases")
        print("== B: new Beats + Complex Pro")
        S.data["B"] = run_side(S, "B", audio, sources)
        S.data["A"] = SA.data.get("A", {})
        S.data["source_onsets"] = {k: len(v[1]) for k, v in sources.items()}
        evaluate(S, findings)
    shutil.rmtree(tmp, ignore_errors=True)
    return S.write_report(
        "Beats warp mode",
        "A = the pre-fix Beats (`TDAW_BEATS_LEGACY=1`): each slice played to its end, then silence until the next onset when slowed down; when sped up the next slice started at full level with no fade. "
        "B = the new Beats (`src/dsp/beats.zig`) with Live's defaults (Preserve: Transients, Transient Loop Mode: back-and-forth, Transient Envelope: 100), plus Complex Pro as the reference. "
        "Each side is its own 3DAW (ReleaseFast, headless engine, `--no-audio --no-plugin-scan`); clips rendered offline at 120 BPM, 48 kHz, each alone. "
        "Material: the \"Warp on voice\" demo's two spoken lines (Sam 5.0 s, Dan 5.3 s; copied, the demo is untouched) and a synthesized 8-beat drum loop. "
        "Clean-room: the behaviour follows Live's manual descriptions of Preserve, Transient Loop Mode and Transient Envelope; nothing was decompiled or copied. "
        "Listen: `audio/<source>-<ratio>x-<old-beats|new-beats|complex-pro>.wav` (16-bit mono copies of the renders).",
        findings)


def fmt(mm):
    j = mm["join_click_db"]
    o = mm["slice_timing"]
    d = mm["detected_onsets"]
    return (f"join clicks {j['over_6db']}/{j['joins']} (worst {j['worst']} dB), clicks anywhere {mm['clicks_anywhere']}, "
            f"silent {mm['silent_pct']} % (source {mm['source_silent_pct']} %), slices in place {o['in_place']}/{o['slices']} "
            f"(mean lag {o['mean_lag_ms']} ms), re-attacks +{d['extra']}, level {mm['level_db']} dB")


def evaluate(S, findings):
    A, B = S.data.get("A", {}), S.data["B"]
    if not A:
        return
    tot = {"A": [0, 0, 0], "B": [0, 0, 0]}  # clicks, spikes, silent-pct excess
    for key in ("sam", "dan", "drums"):
        for ratio in RATIOS:
            a, b, cp = A[f"{key}/{ratio}/old-beats"], B[f"{key}/{ratio}/new-beats"], B[f"{key}/{ratio}/complex-pro"]
            for side, mm in (("A", a), ("B", b)):
                tot[side][0] += mm["join_click_db"]["over_6db"]
                tot[side][1] += mm["clicks_anywhere"]
                tot[side][2] += max(0, mm["silent_pct"] - mm["source_silent_pct"])
            name = f"{key} {ratio}x"
            S.check(name, "no_clicks", b["join_click_db"]["over_6db"] == 0 and b["clicks_anywhere"] == 0, f"B: joins {b['join_click_db']}, anywhere {b['clicks_anywhere']} (A: joins {a['join_click_db']}, anywhere {a['clicks_anywhere']})")
            if ratio > 1:
                # a looped slice whose second half is itself a quiet tail stays quiet: B must at
                # least halve A's silence beyond the source's own
                ea = max(0, a["silent_pct"] - a["source_silent_pct"])
                eb = max(0, b["silent_pct"] - b["source_silent_pct"])
                S.check(name, "gaps_filled_when_slowed", eb <= max(3, 0.5 * ea), f"silent frames beyond the source's {b['source_silent_pct']} %: A +{ea:.1f}, B +{eb:.1f} points")
            st = b["slice_timing"]
            S.check(name, "slices_in_place", st["in_place"] >= 0.9 * st["slices"] and (st["mean_lag_ms"] or 0) < 0.1,
                    f"B {st} / A {a['slice_timing']} / Complex Pro {cp['slice_timing']}")
            S.check(name, "level_within_3db_of_complex_pro", abs(b["level_db"] - cp["level_db"]) < 3, f"B {b['level_db']} dB, Complex Pro {cp['level_db']} dB, A {a['level_db']} dB")
            better = (b["join_click_db"]["over_6db"] < a["join_click_db"]["over_6db"] or b["silent_pct"] < a["silent_pct"] - 1)
            same = (b["join_click_db"]["over_6db"] <= a["join_click_db"]["over_6db"] and b["silent_pct"] <= a["silent_pct"] + 1)
            S.ab(f"{name}: Beats before / after (Complex Pro for reference)",
                 {"label": "A: pre-fix Beats", "steps": ["render"], "correct": fmt(a)},
                 {"label": "B: new Beats", "steps": ["render"], "correct": fmt(b)},
                 ("B: " + ("fewer clicks at the joins" if b["join_click_db"]["over_6db"] < a["join_click_db"]["over_6db"] else "")
                  + ("; " if b["join_click_db"]["over_6db"] < a["join_click_db"]["over_6db"] and b["silent_pct"] < a["silent_pct"] - 1 else "")
                  + ("the slowed slices are filled instead of cut to silence" if b["silent_pct"] < a["silent_pct"] - 1 else "") + ".")
                 if better else ("Tie: no clicks or gaps either way." if same else "A: B is worse here."),
                 {"A": a, "B": b, "complex_pro": cp})
    S.data["totals"] = tot
    for lp in ("off", "forward"):
        mm = B[f"sam/1.5/new-beats-loop-{lp}"]
        S.check(f"sam 1.5x loop {lp}", "measured", True, fmt(mm))
    mm = B["sam/1.5/new-beats-env-50"]
    S.check("sam 1.5x env 50", "quieter_than_env_100", mm["level_db"] < B["sam/1.5/new-beats"]["level_db"], fmt(mm))
    mm = B["drums/1.5/new-beats-preserve-sixteenth"]
    S.check("drums 1.5x Preserve 1/16", "slices_in_place", mm["slice_timing"]["in_place"] == mm["slice_timing"]["slices"], fmt(mm))
    findings += [
        f"**Clicks at slice joins (all 9 cases):** {tot['A'][0]} → {tot['B'][0]} joins with a discontinuity more than 6 dB above both the source's attack and what was already sounding; clicks anywhere {tot['A'][1]} → {tot['B'][1]}. The new slice fades in over 0.4 ms (inside the detector's 0.5 ms pre-roll, so attacks stay sample-exact) while the previous one keeps playing under it for 4 ms.",
        f"**Gaps when slowed down:** silent frames beyond the source's own, summed: {tot['A'][2]:.1f} → {tot['B'][2]:.1f} percentage points. The pre-fix Beats stopped each slice at its end and left silence until the next onset; Live's default Transient Loop Mode (back-and-forth) now fills it, with turns placed where the waveform is most symmetric so the mirrored crossfade does not dip.",
        "**Speech is still Beats:** a slowed syllable is extended by playing its second half backwards and forwards (or looping it, or leaving the gap, per Transient Loop Mode). That is Live's model and it is audible on speech: Complex Pro remains the better choice for voice; Beats is for drums and rhythmic material, now without the clicks and holes.",
    ]


if __name__ == "__main__":
    sys.exit(main())
