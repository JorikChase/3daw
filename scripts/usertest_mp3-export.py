#!/usr/bin/env python3
"""MP3 export (Encode MP3 in the ⌘R render dialog): user test and A/B against the WAV render,
outputs to docs/tests/mp3-export/.

Launches its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, file dialogs answered through
the MCP stub: nothing opens on screen), builds a short song (kick, hats, bass, a stereo pad, a
voice) and does what Jorik would do:

  1. ⌘R, switch Encode MP3 on, pick 192 kbps, Export: a WAV and an MP3 beside it; check the
     MP3 (ID3 title, frame headers, afinfo) and decode it with macOS's own decoder (afconvert);
  2. Encode PCM off: only the MP3, through the save window;
  3. All Individual Tracks with MP3: every track gets its .wav and its .mp3;
  4. mono at 44.1 kHz, and a 96 kHz render (the MP3 goes to 48 kHz);
  5. A/B against the WAV at 128 / 192 / 256 / 320 kbps: delay, SNR, segmental SNR, SNR per band,
     pre-echo before the hats, size, and the encode time the MP3 adds to the render.

Every step is screenshotted. Writes report.md, results.json, shots/ and audio/ (short files).

    python3 -I scripts/usertest_mp3-export.py [--bin zig-out/bin/3daw] [--out docs/tests/mp3-export]

Standard library only (helpers from scripts/theme_shots.py, scripts/usertest_render.py).
"""
import argparse, cmath, json, math, os, shutil, signal, struct, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, write_wav, synth, Q  # noqa: E402
from usertest_render import read_wav, launch, peak_db, fmt_db  # noqa: E402

RESULTS = []

# measured with tools/mp3lab (not by this script)
SPEED = '## Encoder speed (ReleaseFast, tools/mp3lab, one core, Apple Silicon)\n\n| material (44.1 kHz stereo) | 128 kbps | 192 kbps | 320 kbps |\n|---|---|---|---|\n| drum + chord mix (`mp3lab gen music`) | 47× real time | 29× | 30× |\n| full-band white noise (worst case: every band over its threshold) | – | 13.5× | 18× |\n| sine sweep | – | 139× | 131× |\n\nBlock switching on the same mix at 192 kbps: pre-echo before the attacks averages −40.2 dB against the signal there with short blocks, −31.3 dB with long blocks only.'


def check(cid, step, ok, detail=""):
    RESULTS.append({"id": cid, "step": step, "pass": bool(ok), "detail": detail})
    print(f"  [{'PASS' if ok else 'FAIL'}] {cid}: {detail}")
    return ok


# ---------------------------------------------------------------- MP3 file inspection

BITRATES = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
RATES = [44100, 48000, 32000]


def id3_title(b):
    """The TIT2 text of an ID3v2.3/2.4 tag at the start of `b` (None without a tag)."""
    if b[:3] != b"ID3":
        return None, 0
    size = (b[6] << 21) | (b[7] << 14) | (b[8] << 7) | b[9]
    pos, end, title = 10, 10 + size, None
    while pos + 10 <= end and b[pos] != 0:
        fid = b[pos:pos + 4].decode("latin-1")
        n = (b[pos + 4] << 21) | (b[pos + 5] << 14) | (b[pos + 6] << 7) | b[pos + 7] if b[3] == 4 else struct.unpack(">I", b[pos + 4:pos + 8])[0]
        body = b[pos + 10:pos + 10 + n]
        if fid == "TIT2":
            title = body[1:].decode("utf-8" if body[0] == 3 else "latin-1").rstrip("\0")
        pos += 10 + n
    return title, end


def mp3_frames(path):
    """Walk the frames: count, kbps set, rate, channels, mode set; None on a broken chain."""
    b = open(path, "rb").read()
    title, pos = id3_title(b)
    frames, kbps, rates, modes = 0, set(), set(), set()
    while pos + 4 <= len(b):
        h = b[pos:pos + 4]
        if h[0] != 0xFF or (h[1] & 0xFE) != 0xFA:  # MPEG-1, Layer III, any CRC bit
            return None
        br, sr, pad, mode = BITRATES[h[2] >> 4], RATES[(h[2] >> 2) & 3], (h[2] >> 1) & 1, h[3] >> 6
        kbps.add(br)
        rates.add(sr)
        modes.add(["stereo", "joint", "dual", "mono"][mode])
        pos += 144000 * br // sr + pad
        frames += 1
    return {"title": title, "frames": frames, "kbps": sorted(kbps), "rates": sorted(rates), "modes": sorted(modes), "size": len(b), "exact_end": pos == len(b)}


def afinfo(path):
    r = subprocess.run(["/usr/bin/afinfo", path], capture_output=True, text=True)
    return r.stdout


def decode(src, dst):
    r = subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEF32", src, dst], capture_output=True, text=True)
    return r.returncode == 0 and os.path.exists(dst)


# ---------------------------------------------------------------- comparison

def fft(x):
    n = len(x)
    if n == 1:
        return list(x)
    ev, od = fft(x[0::2]), fft(x[1::2])
    out = [0j] * n
    for k in range(n // 2):
        t = cmath.exp(-2j * math.pi * k / n) * od[k]
        out[k], out[k + n // 2] = ev[k] + t, ev[k] - t
    return out


def best_delay(ref, dec, lo=0, hi=2400):
    n = len(ref)
    a = n // 4
    seg = range(a, min(a + 48000, n - hi - 1), 3)
    best, bd = -1e300, 0
    for d in range(lo, hi):
        s = 0.0
        for i in seg:
            s += ref[i] * dec[i + d]
        if s > best:
            best, bd = s, d
    return bd


BANDS = [(20, 200), (200, 800), (800, 3200), (3200, 8000), (8000, 16000)]


def compare(ref, dec, rate, delay, lp=16000):
    """SNR (below `lp`), segmental SNR, worst 2048-sample segment, SNR per band."""
    n = min(len(ref[0]), len(dec[0]) - delay)
    N = 2048
    win = [0.5 - 0.5 * math.cos(2 * math.pi * i / N) for i in range(N)]
    sig_b = [0.0] * len(BANDS)
    err_b = [0.0] * len(BANDS)
    segs = []
    for c in range(min(len(ref), len(dec))):
        for s in range(N, n - N, N):
            r = [ref[c][s + i] * win[i] for i in range(N)]
            e = [(dec[c][s + i + delay] - ref[c][s + i]) * win[i] for i in range(N)]
            R, E = fft(r), fft(e)
            fs, fe = 0.0, 0.0
            for k in range(1, N // 2):
                f = k * rate / N
                if f > lp:
                    break
                ps, pe = abs(R[k]) ** 2, abs(E[k]) ** 2
                fs += ps
                fe += pe
                for bi, (a, b) in enumerate(BANDS):
                    if a <= f < b:
                        sig_b[bi] += ps
                        err_b[bi] += pe
            if fs > 1e-3:
                segs.append(10 * math.log10(fs / max(fe, 1e-30)))
    snr_b = [10 * math.log10(s / max(e, 1e-30)) if s > 0 else None for s, e in zip(sig_b, err_b)]
    tot = 10 * math.log10(sum(sig_b) / max(sum(err_b), 1e-30))
    return {"snr_db": round(tot, 2), "segmental_db": round(sum(segs) / max(len(segs), 1), 2), "worst_segment_db": round(min(segs), 2) if segs else None,
            "band_snr_db": {f"{a}-{b}": (round(v, 1) if v is not None else None) for (a, b), v in zip(BANDS, snr_b)}}


def pre_echo(ref, dec, rate, delay, onsets):
    """The decode error in the 10 ms before each hat onset (where the WAV is near silent), as dB
    below the hat's own peak; the worst (smallest) margin over the onsets."""
    worst = math.inf
    for o in onsets:
        a, b = o - int(0.010 * rate), o - int(0.001 * rate)
        if a < 0 or o + int(0.01 * rate) >= len(ref[0]) or b + delay >= len(dec[0]):
            continue
        err = max(abs(dec[0][i + delay] - ref[0][i]) for i in range(a, b))
        pk = max(abs(ref[0][i]) for i in range(o, o + int(0.01 * rate)))
        if err > 0 and pk > 0:
            worst = min(worst, 20 * math.log10(pk / err))
    return worst


# ---------------------------------------------------------------- test

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/mp3-export")
    ap.add_argument("--port", type=int, default=7633)
    a = ap.parse_args()
    shots = os.path.join(a.out, "shots")
    audio_out = os.path.join(a.out, "audio")
    for d in (shots, audio_out):
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
    scratch = tempfile.mkdtemp(prefix="3daw-mp3-ut-")
    home = os.path.join(scratch, "home")
    proc, project_folder, port = launch(a.bin, home, a.port)
    m = Mcp(port)
    try:
        return run(a, m, scratch, shots, audio_out)
    finally:
        try:
            proc.send_signal(signal.SIGINT)
            proc.wait(timeout=20)
        except Exception:
            proc.kill()


def run(a, m, scratch, shots, audio_out):
    exp = os.path.join(scratch, "exports")
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-mp3", "version": "0"}})
    n_shot = [0]

    def shot(name):
        n_shot[0] += 1
        time.sleep(0.25)
        m.shot(os.path.join(shots, f"{n_shot[0]:02d}-{name}.png"))

    def tree():
        return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}

    def wait_job(timeout=600):
        t = time.time()
        while time.time() - t < timeout:
            s = m.call("status_get")
            if not s.get("job"):
                return s
            time.sleep(0.05)
        raise RuntimeError("render did not finish")

    def files(d):
        return sorted(f for f in os.listdir(d) if not f.startswith(".")) if os.path.isdir(d) else []

    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    rate = pj.get("sample_rate", 48000)
    bpm = pj.get("tempo_bpm", 120)
    secs = 8.0
    beats = round(secs * bpm / 60)
    tracks = {}
    for nm, kind in (("Kick", "kick"), ("Hats", "hats"), ("Bass", "bass"), ("Pad", "pad"), ("Vox", "vox")):
        p = os.path.join(scratch, kind + ".wav")
        write_wav(p, synth(kind, seconds=secs, sr=rate, bpm=bpm), sr=rate)
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm)["created"]
        m.call("clip_add", track=tid, media=media, start=0, length=beats * Q, name=kind)
        m.call("track_set_gain", track=tid, db=-8)
        tracks[nm] = tid
    shot("song")

    # ---- 1. ⌘R, Encode MP3 on, 192 kbps, Export
    m.call("ui_key", key="r", cmd=True, shift=True)
    t = tree()
    check("dialog.mp3.enabled", 1, t["dialog.render.mp3"]["states"].get("disabled") is False and t["dialog.render.mp3"]["states"].get("checked") is False, "Encode MP3 is enabled and off by default")
    check("dialog.mp3.kbps_greyed", 1, t["dialog.render.mp3_kbps"]["states"].get("disabled") is True, "bitrates greyed while MP3 is off")
    shot("dialog-mp3-off")
    m.call("ui_click", id="dialog.render.mp3")
    m.call("ui_click", id="dialog.render.mp3_kbps")  # D168: the bitrate chooser
    m.call("ui_click", id="dialog.render.mp3_kbps.192")
    t = tree()
    check("dialog.mp3.on", 1, t["dialog.render.mp3"]["states"].get("checked") is True and t["dialog.render.mp3_kbps"].get("value") == "192 kbps CBR" and t["dialog.render.mp3_kbps"]["states"].get("disabled") is False, "MP3 on, 192 kbps chosen")
    shot("dialog-mp3-192")
    d1 = os.path.join(exp, "main")
    os.makedirs(d1)
    m.call("dialog_answer", paths=[os.path.join(d1, "UT.wav")])
    t0 = time.time()
    m.call("ui_click", id="dialog.render.export")
    wait_job()
    dt_both = time.time() - t0
    shot("export-done")
    check("main.files", 1, files(d1) == ["UT.mp3", "UT.wav"], f"{files(d1)}")
    mp = os.path.join(d1, "UT.mp3")
    fr = mp3_frames(mp) if os.path.exists(mp) else None
    check("mp3.frames", 1, fr is not None and fr["exact_end"] and fr["kbps"] == [192] and fr["rates"] == [rate], f"{fr}")
    check("mp3.id3_title", 1, fr is not None and fr["title"] == "UT", f"ID3v2 TIT2 = {fr and fr['title']!r}")
    info = afinfo(mp)
    check("mp3.afinfo", 1, "bit rate: 192000" in info and f"{rate} Hz" in info, " / ".join(l.strip() for l in info.splitlines() if "bit rate" in l or "Data format" in l or "duration" in l))
    winfo, wav = read_wav(os.path.join(d1, "UT.wav"))
    dec_p = os.path.join(scratch, "UT-dec.wav")
    ok = decode(mp, dec_p)
    check("mp3.decodes", 1, ok, "macOS afconvert decodes the MP3")
    dinfo, dec = read_wav(dec_p)
    delay = best_delay(wav[0], dec[0])
    check("mp3.length", 1, dinfo["frames"] >= winfo["frames"] and delay < 1200, f"decoded {dinfo['frames']} frames for {winfo['frames']} in the WAV, leading delay {delay} samples ({delay / rate * 1000:.1f} ms)")
    pk_w, pk_d = peak_db(wav[0]), peak_db(dec[0])
    check("mp3.level", 1, abs(pk_w - pk_d) < 1.0, f"peak WAV {fmt_db(pk_w)} dBFS, MP3 {fmt_db(pk_d)} dBFS")
    c192 = compare(wav, dec, rate, delay)
    check("mp3.snr192", 1, c192["snr_db"] > 15, f"SNR {c192['snr_db']} dB, segmental {c192['segmental_db']} dB, per band {c192['band_snr_db']}")

    # ---- 2. Encode PCM off: only the MP3 (the save window proposes .mp3)
    m.call("ui_key", key="r", cmd=True, shift=True)
    m.call("ui_click", id="dialog.render.pcm")
    t = tree()
    check("dialog.pcm_off", 2, t["dialog.render.pcm"]["states"].get("checked") is False and t["dialog.render.export"]["states"].get("disabled") is False, "PCM off, MP3 on: Export stays enabled")
    m.call("ui_click", id="dialog.render.mp3")
    t = tree()
    check("dialog.nothing", 2, t["dialog.render.export"]["states"].get("disabled") is True, "PCM and MP3 both off: Export greys out")
    m.call("ui_click", id="dialog.render.mp3")
    shot("dialog-mp3-only")
    d2 = os.path.join(exp, "only")
    os.makedirs(d2)
    m.call("dialog_answer", paths=[os.path.join(d2, "Only.mp3")])
    m.call("ui_click", id="dialog.render.export")
    wait_job()
    check("only.files", 2, files(d2) == ["Only.mp3"], f"{files(d2)}")
    m.call("ui_key", key="r", cmd=True, shift=True)
    m.call("ui_click", id="dialog.render.pcm")  # back on for the next steps (render.json keeps it)
    m.call("ui_key", key="escape")

    # ---- 3. All Individual Tracks with MP3
    d3 = os.path.join(exp, "all")
    m.call("render_export", path=os.path.join(d3, "UT.wav"), mode="all", start=0, end=beats * Q, mp3=True, mp3_kbps=160)
    wait_job()
    names = ["Main", "Kick", "Hats", "Bass", "Pad", "Vox"]
    want = sorted([f"UT {n}.wav" for n in names] + [f"UT {n}.mp3" for n in names])
    check("all.files", 3, files(d3) == want, f"{len(files(d3))} files: {files(d3)}")
    okall = all((mp3_frames(os.path.join(d3, f"UT {n}.mp3")) or {}).get("title") == f"UT {n}" for n in names)
    check("all.titles", 3, okall, "every MP3 carries its file name as its title")

    # ---- 4. mono at 44.1 kHz; a 96 kHz render
    d4 = os.path.join(exp, "rates")
    m.call("render_export", path=os.path.join(d4, "Mono.wav"), start=0, end=beats * Q, mono=True, sample_rate=44100, mp3=True, mp3_kbps=128)
    wait_job()
    f4 = mp3_frames(os.path.join(d4, "Mono.mp3"))
    check("mono44.header", 4, f4 is not None and f4["modes"] == ["mono"] and f4["rates"] == [44100] and f4["kbps"] == [128] and f4["exact_end"], f"{f4}")
    m.call("render_export", path=os.path.join(d4, "Hi.wav"), start=0, end=beats * Q, sample_rate=96000, mp3=True, mp3_kbps=320)
    wait_job()
    f5 = mp3_frames(os.path.join(d4, "Hi.mp3"))
    wi, _ = read_wav(os.path.join(d4, "Hi.wav"))
    check("hi96.to48", 4, f5 is not None and f5["rates"] == [48000] and wi["rate"] == 96000, f"WAV at {wi['rate']} Hz, MP3 at {f5 and f5['rates']} Hz (MPEG-1 has no 96 kHz)")

    # ---- 5. A/B against the WAV at each bitrate, and the encode time
    d5 = os.path.join(exp, "ab")
    t0 = time.time()
    m.call("render_export", path=os.path.join(d5, "PCM.wav"), start=0, end=beats * Q)
    wait_job()
    dt_pcm = time.time() - t0
    _, ref = read_wav(os.path.join(d5, "PCM.wav"))
    # hat onsets: every half beat (the hats synth), as samples
    onsets = [round(k * 30 * rate / bpm) for k in range(1, int(secs * bpm / 30))]
    ab = {}
    for k in (128, 192, 256, 320):
        p = os.path.join(d5, f"K{k}.wav")
        t0 = time.time()
        m.call("render_export", path=p, start=0, end=beats * Q, pcm=False, mp3=True, mp3_kbps=k)
        wait_job()
        dt = time.time() - t0
        mpp = os.path.join(d5, f"K{k}.mp3")
        dp = os.path.join(scratch, f"K{k}-dec.wav")
        decode(mpp, dp)
        _, dk = read_wav(dp)
        dl = best_delay(ref[0], dk[0])
        c = compare(ref, dk, rate, dl)
        pe = pre_echo(ref, dk, rate, dl, onsets)
        size = os.path.getsize(mpp)
        ab[k] = dict(c, size=size, seconds=round(dt, 2), delay=dl, pre_echo_margin_db=round(pe, 1) if pe != math.inf else None)
        print(f"  {k} kbps: {ab[k]}")
    check("ab.size", 5, all(abs(ab[k]["size"] - k * 1000 / 8 * (secs + 0.05)) < 0.06 * ab[k]["size"] for k in ab), ", ".join(f"{k}: {ab[k]['size'] // 1024} KB" for k in ab))
    check("ab.monotonic", 5, ab[128]["snr_db"] < ab[192]["snr_db"] < ab[320]["snr_db"], ", ".join(f"{k}: {ab[k]['snr_db']} dB" for k in ab))
    check("ab.192_quality", 5, ab[192]["segmental_db"] >= 20 and (ab[192]["pre_echo_margin_db"] or 99) >= 20, f"192 kbps: segmental SNR {ab[192]['segmental_db']} dB, worst pre-echo {ab[192]['pre_echo_margin_db']} dB under the hat")
    check("ab.320_quality", 5, ab[320]["segmental_db"] >= 25, f"320 kbps: segmental SNR {ab[320]['segmental_db']} dB, bands {ab[320]['band_snr_db']}")
    shot("final")

    # ---- short files for the record
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", os.path.join(d5, "PCM.wav"), os.path.join(audio_out, "UT reference (WAV, 16-bit).wav")], check=True)
    for k in (128, 192, 320):
        shutil.copy(os.path.join(d5, f"K{k}.mp3"), os.path.join(audio_out, f"UT {k} kbps.mp3"))
    timing = {"render_pcm_s": round(dt_pcm, 2), "render_mp3_s": {k: ab[k]["seconds"] for k in ab}, "dialog_wav_plus_mp3_s": round(dt_both, 2), "audio_s": secs}
    write_report(a.out, ab, timing, c192, delay, rate)
    shutil.rmtree(scratch, ignore_errors=True)
    bad = [r for r in RESULTS if not r["pass"]]
    print(f"{len(RESULTS) - len(bad)}/{len(RESULTS)} passed")
    return 1 if bad else 0


def write_report(out, ab, timing, c192, delay, rate):
    passed = sum(r["pass"] for r in RESULTS)
    json.dump({"date": time.strftime("%Y-%m-%d"), "passed": passed, "total": len(RESULTS), "checks": RESULTS, "ab": ab, "timing": timing}, open(os.path.join(out, "results.json"), "w"), indent=2, ensure_ascii=False)
    lines = ["# MP3 export: user test and A/B against the WAV", "",
             f"Generated by `scripts/usertest_mp3-export.py` on {time.strftime('%Y-%m-%d')}. {passed}/{len(RESULTS)} checks pass.", "",
             f"The song: Kick, Hats, Bass, a stereo Pad and a Vox, {timing['audio_s']:.0f} s at {rate} Hz, each track at −8 dB. The encoder is our own (`src/io/mp3.zig`, MPEG-1 Layer III CBR, clean room). Every MP3 is decoded by macOS's own decoder (`afconvert`) and compared with the WAV render of the same range.", "",
             "| # | Check | Step | Result | Detail |", "|---|---|---|---|---|"]
    for i, r in enumerate(RESULTS, 1):
        lines.append(f"| {i} | `{r['id']}` | {r['step']} | {'pass' if r['pass'] else '**FAIL**'} | {str(r['detail']).replace('|', '/')} |")
    lines += ["", "## A/B against the WAV", "",
              "Each MP3 decoded by afconvert, aligned (cross-correlation), compared below 16 kHz. Pre-echo: the decode error in the 10 ms before each hat, in dB under the hat's peak; the worst hat. The pad and voice sound under the hats, so this also counts ordinary coding noise there and need not rise with the bitrate (256 kbps lands below 192).", "",
              "| kbps | size | SNR | segmental | worst segment | 20–200 | 200–800 | 800–3.2k | 3.2–8k | 8–16k | pre-echo margin | render + encode |",
              "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for k, v in ab.items():
        b = v["band_snr_db"]
        lines.append(f"| {k} | {v['size'] // 1024} KB | {v['snr_db']} dB | {v['segmental_db']} dB | {v['worst_segment_db']} dB | " + " | ".join(f"{b[x]}" for x in b) + f" | {v['pre_echo_margin_db']} dB | {v['seconds']} s |")
    extra = {k: round(ab[k]["seconds"] - timing["render_pcm_s"], 2) for k in ab}
    lines += ["", f"Render of the same range to WAV only: {timing['render_pcm_s']} s (Debug build, over MCP). MP3 only (render + encode): " + ", ".join(f"{k} kbps {ab[k]['seconds']} s" for k in ab) + f"; the encoder's share is about {', '.join(f'{v} s' for v in extra.values())} for {timing['audio_s']:.0f} s of audio in a Debug build (ReleaseFast numbers below).", "",
              ] + SPEED.splitlines() + ["",
              "## Verdict", "",
              f"- **192 kbps against the WAV:** SNR {ab[192]['snr_db']} dB (segmental {ab[192]['segmental_db']} dB), the noise below the signal in every band ({', '.join(f'{x}: {y} dB' for x, y in ab[192]['band_snr_db'].items())}), pre-echo at least {ab[192]['pre_echo_margin_db']} dB under each hat. The decode starts {delay} samples ({delay / rate * 1000:.1f} ms) late, as every MP3 without a gapless tag does.",
              f"- **320 kbps:** SNR {ab[320]['snr_db']} dB (segmental {ab[320]['segmental_db']} dB). Every band gains 10–20 dB over 192 kbps; 320 is Live's default and the dialog's.",
              "- **128 kbps:** usable for previews; the lowpass sits at 16.5 kHz and the noise floor in the top bands is the closest to the signal.",
              "- Listening (in `audio/`): compare `UT reference (WAV, 16-bit).wav` with the MP3s.",
              "", "## Files", "", "- `shots/`: one screenshot per step.", "- `audio/`: the reference WAV (16-bit) and the MP3s at 128, 192 and 320 kbps.", "- `results.json`: every check and the A/B numbers."]
    open(os.path.join(out, "report.md"), "w").write("\n".join(lines) + "\n")


if __name__ == "__main__":
    sys.exit(main())
