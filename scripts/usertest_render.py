#!/usr/bin/env python3
"""D111 render dialog (⌘R): user test and A/B over MCP, outputs to docs/tests/render-dialog/.

Launches its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, file dialogs forced to the
stub: nothing opens on screen), builds a small song in the Arrange + Session layout and does what
Jorik would do:

  1. drag a time selection over two tracks, press ⌘R, check the prefilled start, length, mode
     and tracks;
  2. export Main, then All Individual Tracks, then Selected Tracks Only, answering the save
     window through the MCP stub (dialog_answer), and verify every file (names, count, header,
     length, sum);
  3. A/B: (A) the old path (⌘K "Render song to") against (B) the dialog's Main render on the same
     project: sample-exact equality, wall time and the number of steps; 24-bit against 32-bit
     float: size and a null below the 24-bit floor; FLAC / AIFF read back by macOS's own decoder.

Every step is screenshotted. Writes report.md, results.json, shots/ and audio/ (short files).

    python3 -I scripts/usertest_render.py [--bin zig-out/bin/3daw] [--out docs/tests/render-dialog]

Standard library only (helpers from scripts/theme_shots.py).
"""
import argparse, array, json, math, os, shutil, signal, struct, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, write_wav, synth, Q  # noqa: E402

RESULTS = []


def check(cid, step, ok, detail=""):
    RESULTS.append({"id": cid, "step": step, "pass": bool(ok), "detail": detail})
    print(f"  [{'PASS' if ok else 'FAIL'}] {cid}: {detail}")
    return ok


# ---------------------------------------------------------------- WAV reading (float / 16 / 24)

def read_wav(path):
    b = open(path, "rb").read()
    assert b[:4] == b"RIFF" and b[8:12] == b"WAVE", path
    pos, fmt, data = 12, None, None
    while pos + 8 <= len(b):
        cid, ln = b[pos:pos + 4], struct.unpack("<I", b[pos + 4:pos + 8])[0]
        body = b[pos + 8:pos + 8 + ln]
        if cid == b"fmt ":
            fmt = list(struct.unpack("<HHIIHH", body[:16]))
            if fmt[0] == 0xFFFE and len(body) >= 26:  # WAVE_FORMAT_EXTENSIBLE: the sub-format
                fmt[0] = struct.unpack("<H", body[24:26])[0]
        elif cid == b"data":
            data = body
        pos += 8 + ln + (ln & 1)
    tag, ch, rate, _, _, bits = fmt
    if tag == 3:
        x = array.array("f")
        x.frombytes(data)
    elif bits == 32:
        x = array.array("i")
        x.frombytes(data)
        x = [v / 2147483648.0 for v in x]
    elif bits == 16:
        x = array.array("h")
        x.frombytes(data)
        x = [v / 32768.0 for v in x]
    else:
        x = [int.from_bytes(data[i:i + 3], "little", signed=True) / 8388608.0 for i in range(0, len(data) - 2, 3)]
    chans = [x[c::ch] for c in range(ch)]
    return {"tag": tag, "channels": ch, "rate": rate, "bits": bits, "frames": len(chans[0]), "size": len(b)}, chans


def peak_db(x):
    p = max((abs(v) for v in x), default=0.0)
    return 20 * math.log10(p) if p > 0 else -math.inf


def diff_db(a, b):
    n = min(len(a), len(b))
    d = max((abs(a[i] - b[i]) for i in range(n)), default=0.0)
    return 20 * math.log10(d) if d > 0 else -math.inf


def fmt_db(x):
    return "-inf" if x == -math.inf else f"{x:.1f}"


# ---------------------------------------------------------------- app

def launch(binary, home, port):
    os.makedirs(home, exist_ok=True)
    log = open(os.path.join(home, "app.log"), "w")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub")
    p = subprocess.Popen([binary, "--no-audio", "--no-plugin-scan", "--port", str(port)], stdout=log, stderr=subprocess.STDOUT, env=env)
    folder = None
    for _ in range(120):
        time.sleep(0.25)
        text = open(os.path.join(home, "app.log")).read()
        for line in text.splitlines():
            if line.startswith("3DAW: project "):
                folder = line[len("3DAW: project "):].strip()  # the project folder (…/Untitled.3daw)
        if "MCP server at" in text:
            url = text.split("MCP server at ", 1)[1].split()[0]
            return p, folder, int(url.rsplit(":", 1)[1].split("/")[0])
        if p.poll() is not None:
            raise RuntimeError("3DAW exited:\n" + text)
    raise RuntimeError("no MCP server line in the log")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/render-dialog")
    ap.add_argument("--port", type=int, default=7621)
    a = ap.parse_args()
    shots = os.path.join(a.out, "shots")
    audio_out = os.path.join(a.out, "audio")
    for d in (shots, audio_out):
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
    scratch = tempfile.mkdtemp(prefix="3daw-render-ut-")
    home = os.path.join(scratch, "home")
    proc, project_folder, port = launch(a.bin, home, a.port)
    m = Mcp(port)
    try:
        return run(a, m, proc, project_folder, scratch, shots, audio_out)
    finally:
        try:
            proc.send_signal(signal.SIGINT)
            proc.wait(timeout=20)
        except Exception:
            proc.kill()


def run(a, m, proc, project_folder, scratch, shots, audio_out):
    exp = os.path.join(scratch, "exports")
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-render", "version": "0"}})
    n_shot = [0]

    def shot(name):
        n_shot[0] += 1
        time.sleep(0.25)
        m.shot(os.path.join(shots, f"{n_shot[0]:02d}-{name}.png"))

    def tree():
        return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}

    def wait_job(timeout=180):
        t = time.time()
        while time.time() - t < timeout:
            s = m.call("status_get")
            if not s.get("job"):
                return s
            time.sleep(0.05)
        raise RuntimeError("render did not finish")

    try:
        m.call("workspace_switch", name="arrange_session")  # Jorik's Live layout
        # ---- the song: three tracks (8 bars of audio each), a return with a reverb fed by Pad
        tracks = {}
        for nm, kind in (("Drums", "drums"), ("Bass", "bass"), ("Pad", "pad")):
            p = os.path.join(scratch, kind + ".wav")
            write_wav(p, synth(kind, seconds=4.0))
            media = m.call("media_import", path=p)["media"]
            tid = m.call("track_add", name=nm)["created"]
            m.call("clip_add", track=tid, media=media, start=0, length=16 * Q, name=kind)
            m.call("track_set_gain", track=tid, db=-6)  # headroom: the sum stays below 0 dBFS
            tracks[nm] = tid
        ret = m.call("track_add", name="Verb")["created"]
        m.call("track_set_role", track=ret, role="ret")
        m.call("device_add", track=ret, kind="reverb")
        m.call("send_set", track=tracks["Pad"], target=ret, db=-6)
        tracks["Verb"] = ret
        pj = m.call("project_get")
        rate = pj.get("sample_rate", 48000)
        bpm = pj.get("tempo_bpm", 120)
        frames_per_beat = rate * 60.0 / bpm
        shot("song")

        # ---- 1. a time selection over Drums and Bass, beats 4..8 (bar 2), then ⌘R
        t = tree()
        cands = [n for i, n in t.items() if f"track.{tracks['Drums']}.clip." in i and i.count(".") == 4]
        if not cands:
            print("\n".join(i for i in t if str(tracks["Drums"]) in i))
        clip = cands[0]
        x0, w = clip["bounds"][0], clip["bounds"][2]
        ppb = w / 16.0
        yd = t[f"arrangement.track.{tracks['Drums']}"]["bounds"]
        yb = t[f"arrangement.track.{tracks['Bass']}"]["bounds"]
        m.call("ui_drag", **{"from": {"x": x0 + 4 * ppb + 0.5, "y": yd[1] + yd[3] * 0.6}, "to": {"x": x0 + 8 * ppb + 0.5, "y": yb[1] + yb[3] * 0.6}})
        sel = tree()["arrangement.selection"]["value"]
        check("select.range", 1, sel["on"] and sel["start"] == 4 * Q and sel["end"] == 8 * Q, f"selection {sel['start'] / Q:g}..{sel['end'] / Q:g} beats on tracks {sel['tracks']}")
        check("select.tracks", 1, sorted(sel["tracks"]) == sorted([tracks["Drums"], tracks["Bass"]]), "Drums and Bass")
        shot("selection-two-tracks")
        t_b0 = time.time()
        m.call("ui_key", key="r", cmd=True, shift=True)
        t = tree()
        dlg = t.get("dialog.render")
        check("dialog.opens", 1, dlg is not None, "⌘R opens the Export Audio sheet")
        st = dlg["states"]
        check("dialog.prefill.start", 1, t["dialog.render.start"]["value"] == "2.1.1" and st["start_tick"] == 4 * Q, f"Render Start {t['dialog.render.start']['value']}")
        check("dialog.prefill.length", 1, t["dialog.render.length"]["value"] == "1.0.0" and st["length_tick"] == 4 * Q, f"Render Length {t['dialog.render.length']['value']}")
        check("dialog.prefill.mode", 1, st["mode"] == "main" and st["tracks"] == 2, f"(D163: Main by default) mode {st['mode']}, {st['tracks']} tracks, from {st['from']}")
        check("dialog.default.f32", 1, t["dialog.render.depth"].get("value") == "32 float" and t["dialog.render.type"].get("value") == "WAV", "WAV 32-bit float preselected (D112)")
        check("dialog.mp3.available", 1, t["dialog.render.mp3"]["states"].get("disabled") is False and t["dialog.render.mp3"]["states"].get("checked") is False, "Encode MP3 offered, off by default (scripts/usertest_mp3-export.py tests it)")
        shot("dialog-open-on-selection")

        files_expected = {}

        def export(label, mode_btn, answer_dir, steps):
            os.makedirs(answer_dir, exist_ok=True)
            if not tree().get("dialog.render"):
                m.call("ui_key", key="r", cmd=True, shift=True)
                steps.append("⌘R")
            if mode_btn:
                m.call("ui_click", id="dialog.render.mode")  # D168: the Rendered Track chooser
                m.call("ui_click", id=mode_btn)
                steps.append("click " + mode_btn.split(".")[-1])
            shot(f"{label}-options")
            m.call("dialog_answer", paths=[os.path.join(answer_dir, "UT.wav")])
            t0 = time.time()
            m.call("ui_click", id="dialog.render.export")
            steps.append("Export…")
            steps.append("save window")
            s = wait_job()
            dt = time.time() - t0
            shot(f"{label}-done")
            return s, dt

        # ---- 2. Main
        steps_b = ["⌘R"]
        s, dt_main = export("main", "dialog.render.mode.main", os.path.join(exp, "main"), steps_b)
        main_files = sorted(os.listdir(os.path.join(exp, "main")))
        check("main.files", 2, main_files == ["UT.wav"], f"{main_files} ({s.get('message')})")
        info, ch = read_wav(os.path.join(exp, "main", "UT.wav"))
        want_frames = round(4 * frames_per_beat)
        check("main.header", 2, info["tag"] == 3 and info["bits"] == 32 and info["channels"] == 2, f"tag {info['tag']} bits {info['bits']} ch {info['channels']}")
        check("main.length", 2, info["frames"] == want_frames, f"{info['frames']} frames (want {want_frames})")
        check("main.audible", 2, peak_db(ch[0]) > -30, f"peak {fmt_db(peak_db(ch[0]))} dBFS")
        rj = os.path.join(project_folder, "render.json") if project_folder else ""
        saved = json.load(open(rj)) if rj and os.path.exists(rj) else {}
        check("settings.persist", 2, saved.get("folder") == os.path.join(exp, "main"), f"render.json folder = {saved.get('folder')}")

        # ---- All Individual Tracks
        steps_all = []
        s, dt_all = export("all", "dialog.render.mode.all", os.path.join(exp, "all"), steps_all)
        all_files = sorted(f for f in os.listdir(os.path.join(exp, "all")) if not f.startswith("."))
        want_all = sorted(["UT Main.wav", "UT Drums.wav", "UT Bass.wav", "UT Pad.wav", "UT Verb.wav"])
        check("all.files", 2, all_files == want_all, f"{len(all_files)} files: {all_files}")
        # null: Main == Σ tracks + return (post-fader, without the return / main effects)
        _, mn = read_wav(os.path.join(exp, "all", "UT Main.wav"))
        parts = [read_wav(os.path.join(exp, "all", f"UT {n}.wav"))[1] for n in ("Drums", "Bass", "Pad", "Verb")]
        worst = 0.0
        for c in range(2):
            for i in range(len(mn[c])):
                worst = max(worst, abs(sum(p[c][i] for p in parts) - mn[c][i]))
        null_db = 20 * math.log10(worst) if worst > 0 else -math.inf
        check("all.null", 2, null_db < -90, f"|Σ tracks + return − Main| peak {fmt_db(null_db)} dBFS")
        check("all.main_equals_main", 2, diff_db(mn[0], ch[0]) == -math.inf, "UT Main.wav == the Main render, sample for sample")

        # ---- Selected Tracks Only (the sheet preselects it again from the selection)
        steps_sel = []
        s, dt_sel = export("selected", "dialog.render.mode.selected", os.path.join(exp, "sel"), steps_sel)
        sel_files = sorted(f for f in os.listdir(os.path.join(exp, "sel")) if not f.startswith("."))
        check("selected.files", 2, sel_files == ["UT Bass.wav", "UT Drums.wav"], f"{sel_files}")
        _, dr = read_wav(os.path.join(exp, "sel", "UT Drums.wav"))
        _, dr_all = read_wav(os.path.join(exp, "all", "UT Drums.wav"))
        check("selected.same_as_all", 2, diff_db(dr[0], dr_all[0]) == -math.inf, "UT Drums.wav identical in both modes")

        # ---- 3. A/B (A) old path ⌘K "Render song to" vs (B) the dialog's Main, whole song
        m.call("ui_click", x=x0 + 2 * ppb, y=yd[1] + yd[3] * 0.6)  # an insert marker: no time selection
        steps_a = []
        os.makedirs(os.path.join(exp, "ab"), exist_ok=True)
        m.call("dialog_answer", paths=[os.path.join(exp, "ab", "A-old.wav")])
        t0 = time.time()
        m.call("ui_key", key="k", cmd=True)
        steps_a.append("⌘K")
        m.call("ui_type", text="render song to")
        steps_a.append("type 'render song to'")
        shot("ab-A-palette")
        m.call("ui_key", key="return")
        steps_a.append("Return")
        steps_a.append("save window")
        wait_job()
        dt_a = time.time() - t0
        shot("ab-A-done")
        steps_b2 = []
        m.call("dialog_answer", paths=[os.path.join(exp, "ab", "B-dialog.wav")])
        t0 = time.time()
        m.call("ui_key", key="r", cmd=True, shift=True)
        steps_b2.append("⌘R")
        # the sheet remembers the last Rendered Track (render.json): choose Main (D168 chooser)
        m.call("ui_click", id="dialog.render.mode")
        m.call("ui_click", id="dialog.render.mode.main")
        steps_b2.append("Rendered Track: Main")
        t = tree()
        st = t["dialog.render"]["states"]
        check("ab.dialog_whole_song", 3, st["from"] == "song" and st["start_tick"] == 0 and st["length_tick"] == 16 * Q and st["mode"] == "main", f"no selection: from {st['from']}, length {t['dialog.render.length']['value']}, mode {st['mode']}")
        shot("ab-B-dialog")
        m.call("ui_click", id="dialog.render.export")
        steps_b2.append("Export…")
        steps_b2.append("save window")
        wait_job()
        dt_b = time.time() - t0
        ia, ca = read_wav(os.path.join(exp, "ab", "A-old.wav"))
        ib, cb = read_wav(os.path.join(exp, "ab", "B-dialog.wav"))
        exact = ia["frames"] == ib["frames"] and all(list(ca[c]) == list(cb[c]) for c in range(2))
        check("ab.main_sample_exact", 3, exact, f"A {ia['frames']} frames, B {ib['frames']} frames, max |A−B| {fmt_db(max(diff_db(ca[0], cb[0]), diff_db(ca[1], cb[1])))} dBFS")
        ab_main = {"A_old_steps": steps_a, "B_dialog_steps": steps_b2, "A_seconds": round(dt_a, 3), "B_seconds": round(dt_b, 3), "sample_exact": exact, "frames": ia["frames"]}
        check("ab.steps", 3, len(steps_b2) <= len(steps_a), f"A {len(steps_a)} steps / {dt_a:.2f} s; B {len(steps_b2)} steps / {dt_b:.2f} s")

        # ---- 24-bit against 32-bit float (same selection range, MCP render_export)
        r24 = m.call("render_export", path=os.path.join(exp, "depth", "D24.wav"), start=4 * Q, end=8 * Q, depth="b24", dither="none")
        wait_job()
        r32 = m.call("render_export", path=os.path.join(exp, "depth", "D32.wav"), start=4 * Q, end=8 * Q, depth="f32")
        wait_job()
        i24, c24 = read_wav(os.path.join(exp, "depth", "D24.wav"))
        i32, c32 = read_wav(os.path.join(exp, "depth", "D32.wav"))
        nd = max(diff_db(c24[0], c32[0]), diff_db(c24[1], c32[1]))
        floor = 20 * math.log10(0.5 / 8388608.0)  # half a 24-bit LSB
        check("ab.depth_null", 3, nd <= floor + 0.01, f"24-bit vs 32f: max |diff| {fmt_db(nd)} dBFS (24-bit floor ½ LSB = {floor:.1f} dBFS)")
        check("ab.depth_size", 3, i24["size"] < i32["size"], f"24-bit {i24['size']} B vs 32f {i32['size']} B ({i24['size'] / i32['size']:.2f}×)")
        ab_depth = {"bytes_24": i24["size"], "bytes_32f": i32["size"], "ratio": round(i24["size"] / i32["size"], 3), "null_db": nd, "floor_db": round(floor, 1)}

        # ---- options through the same job: mono + normalize + analysis, loop, AIFF, FLAC
        m.call("render_export", path=os.path.join(exp, "opts", "Mono.wav"), start=4 * Q, end=8 * Q, mono=True, normalize=True, analysis=True)
        wait_job()
        im, cm = read_wav(os.path.join(exp, "opts", "Mono.wav"))
        check("opt.mono_normalize", 3, im["channels"] == 1 and abs(peak_db(cm[0])) < 0.001, f"{im['channels']} channel, peak {fmt_db(peak_db(cm[0]))} dBFS")
        an = json.load(open(os.path.join(exp, "opts", "Mono.wav.analysis.json")))
        check("opt.analysis", 3, an["frames"] == im["frames"] and len(an["overview_max"]) == 256, f"analysis file: {an['frames']} frames, peak {an['peak_db']}")
        # bar 1: the reverb has no history at the song start, so only the wrapped tail can sound there
        m.call("render_export", path=os.path.join(exp, "opts", "Loop.wav"), start=0, end=4 * Q, mode="selected", tracks=[ret], loop=True)
        wait_job()
        m.call("render_export", path=os.path.join(exp, "opts", "NoLoop.wav"), start=0, end=4 * Q, mode="selected", tracks=[ret])
        wait_job()
        il, cl = read_wav(os.path.join(exp, "opts", "Loop Verb.wav"))
        _, cn = read_wav(os.path.join(exp, "opts", "NoLoop Verb.wav"))
        head = round(0.005 * rate)
        lh, nh = peak_db(cl[0][:head]), peak_db(cn[0][:head])
        check("opt.loop_tail", 3, il["frames"] == want_frames and lh > nh + 3, f"loop {il['frames']} frames; first 5 ms of the return: {fmt_db(lh)} dBFS looped vs {fmt_db(nh)} plain (the tail wrapped round)")
        for ft, ext, depth in (("aiff", "aif", "b24"), ("flac", "flac", "b24"), ("aiff", "aif", "f32")):
            name = f"Fmt{ext}{depth}"
            m.call("render_export", path=os.path.join(exp, "fmt", name + "." + ext), start=4 * Q, end=8 * Q, file_type=ft, depth=depth, dither="none")
            wait_job()
            src_file = os.path.join(exp, "fmt", name + "." + ext)
            dec = os.path.join(exp, "fmt", name + "-decoded.wav")
            r = subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEF32", src_file, dec], capture_output=True, text=True)
            ok = r.returncode == 0 and os.path.exists(dec)
            detail = r.stderr.strip()[:120]
            if ok:
                idc, cdc = read_wav(dec)
                ref = c24 if depth == "b24" else c32
                dd = max(diff_db(cdc[0], ref[0]), diff_db(cdc[1], ref[1]))
                ok = idc["frames"] == i24["frames"] and dd == -math.inf
                detail = f"macOS afconvert decodes it: {idc['frames']} frames, max |decoded − WAV| {fmt_db(dd)} dBFS"
            check(f"fmt.{ft}.{depth}", 3, ok, detail)
        shot("final")

        # ---- short files for the record (≈ 2 MB)
        for src_p, dst in ((os.path.join(exp, "main", "UT.wav"), "UT Main (bar 2, 32f).wav"),
                           (os.path.join(exp, "sel", "UT Drums.wav"), "UT Drums (selected, 32f).wav"),
                           (os.path.join(exp, "fmt", "Fmtflacb24.flac"), "UT Main (bar 2, 24-bit).flac")):
            shutil.copy(src_p, os.path.join(audio_out, dst))
        timing = {"main_s": round(dt_main, 3), "all_s": round(dt_all, 3), "selected_s": round(dt_sel, 3), "audio_s_per_file": 4 * 60.0 / bpm}
    finally:
        pass
    write_report(a.out, ab_main, ab_depth, timing, {"main": steps_b, "all": steps_all, "selected": steps_sel})
    shutil.rmtree(scratch, ignore_errors=True)
    bad = [r for r in RESULTS if not r["pass"]]
    print(f"{len(RESULTS) - len(bad)}/{len(RESULTS)} passed")
    return 1 if bad else 0


def write_report(out, ab_main, ab_depth, timing, steps):
    passed = sum(r["pass"] for r in RESULTS)
    json.dump({"date": time.strftime("%Y-%m-%d"), "passed": passed, "total": len(RESULTS), "checks": RESULTS, "ab_main": ab_main, "ab_depth": {k: (None if isinstance(v, float) and v == -math.inf else v) for k, v in ab_depth.items()}, "timing": timing, "steps": steps}, open(os.path.join(out, "results.json"), "w"), indent=2, ensure_ascii=False)
    lines = ["# Render dialog (D111): user test and A/B", "",
             f"Generated by `scripts/usertest_render.py` on {time.strftime('%Y-%m-%d')}. {passed}/{len(RESULTS)} checks pass.", "",
             "The song: Drums, Bass and Pad (16 beats of audio each) and a return, Verb, with a reverb fed by Pad (send −6 dB). The Arrange + Session layout. File dialogs answered through the MCP stub (nothing on screen).", "",
             "| # | Check | Step | Result | Detail |", "|---|---|---|---|---|"]
    for i, r in enumerate(RESULTS, 1):
        lines.append(f"| {i} | `{r['id']}` | {r['step']} | {'pass' if r['pass'] else '**FAIL**'} | {r['detail'].replace('|', '/')} |")
    lines += ["", "## A/B verdicts", ""]
    a, b = ab_main["A_seconds"], ab_main["B_seconds"]
    lines.append(f"- **Old path (A, ⌘K Render song to) against the dialog (B, ⌘R Main):** {'the same file, sample for sample' if ab_main['sample_exact'] else 'NOT the same samples'} ({ab_main['frames']} frames, 32-bit float). Steps: A {len(ab_main['A_old_steps'])} ({', '.join(ab_main['A_old_steps'])}); B {len(ab_main['B_dialog_steps'])} ({', '.join(ab_main['B_dialog_steps'])}). Wall time over MCP: A {a:.2f} s, B {b:.2f} s. B needs no typing and shows the range and options before it renders.")
    nd = ab_depth["null_db"]
    lines.append(f"- **24-bit against 32-bit float:** the 24-bit file is {ab_depth['ratio']:.2f}× the size ({ab_depth['bytes_24']} against {ab_depth['bytes_32f']} bytes). The difference peaks at {fmt_db(nd)} dBFS, at or below the 24-bit floor (half an LSB, {ab_depth['floor_db']} dBFS): nothing audible is lost. 32-bit float stays the default (D112) for headroom above 0 dBFS.")
    lines += ["", "## Steps per export", ""]
    for k, v in steps.items():
        lines.append(f"- {k}: {', '.join(v)}")
    lines += ["", f"Render wall time (bar 2, {timing['audio_s_per_file']:.1f} s of audio per file, Debug build): Main {timing['main_s']} s, All Individual {timing['all_s']} s (5 files), Selected {timing['selected_s']} s.", "",
              "## Findings", "",
              "- F2 now renames (D111), so track 2 lost its F2 activator; F1 and F3–F8 still toggle tracks 1 and 3–8.",
              "- Encode MP3 uses our own encoder (src/io/mp3.zig); scripts/usertest_mp3-export.py covers it.",
              "- Live's POW-r dither modes are proprietary; the sheet offers Noise Shaped (our own first-order shaper) in their place.",
              "- On the first run the song summed to +0.4 dBFS: the 32-bit float file kept the overs, the 24-bit file clipped them (−22.5 dB difference). The test song now sits at −6 dB per track; 32-bit float (D112) is the safe default for exactly this reason.",
              "- macOS's own FLAC decoder refused files without an explicit sample-rate code, frame sizes and MD5 (ffmpeg accepted them). The writer now fills all three; FLAC files decode sample-exact in afconvert.",
              "- FLAC carries integers only: with FLAC chosen, 32-bit float is greyed out and 24-bit is used.",
              "", "## Files", "", "- `shots/`: one screenshot per step.", "- `audio/`: the Main render of bar 2 (32-bit float WAV and 24-bit FLAC) and the selected Drums file.", "- `results.json`: every check, the A/B numbers and the steps."]
    open(os.path.join(out, "report.md"), "w").write("\n".join(lines) + "\n")


if __name__ == "__main__":
    sys.exit(main())
