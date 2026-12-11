#!/usr/bin/env python3
"""D130 user test: a Live set with configured, automated third-party plug-ins opens and plays as
in Live, and plug-in tracks freeze to audio that is kept (scripts/usertest_plugin_freeze.py).

Runs a private headless 3DAW (`--headless --no-audio --no-plugin-scan`, scratch HOME, file
dialogs on the MCP stub: no window, nothing comes to the front; the machine's cached plug-in
catalog is used, so nothing is scanned or probed). It never touches Ableton Live: the set is read
as a file only, from a scratch copy the caller passes in.

  1. Open the set (project_open_als): every VST3/AU device loads with the state Live saved, its
     automation envelopes become lanes of the plug-in's own parameters, its on/off switch too.
     Checked against the set itself (parsed here): the lanes' parameter ids exist in the loaded
     plug-in under Live's parameter names, and the loaded plug-ins' parameter values are Live's
     saved values (not the defaults).
  2. Freeze the plug-in track with the most automation: the frozen audio is project media, the
     devices stay (bypassed, settings kept), the lane is drawn iced, the track menu offers
     Unfreeze Track / Flatten. A/B: the frozen track's stem against its live render (and a
     second live render, to see whether the plug-in renders the same twice at all).
  3. Save, reopen: still frozen, the frozen file is in media/, its stem is bit-identical to the
     one before the save (the audio is kept, never rendered again).
  4. Unfreeze (live again), undo (frozen again: the media survives in the history), redo.
  5. Flatten on a second frozen track: devices replaced by the audio; undo restores them.

    zig build -Doptimize=ReleaseFast
    python3 scripts/usertest_plugin_freeze.py /scratch/copy/of/set.als [--label P6] [--binary zig-out/bin/3daw]

Writes docs/tests/plugin-freeze/ (report.md, results.json; headless: no screenshots, the track
menu and the iced lane are checked by src/ui/ctx_menu_test.zig). Set and track names are not
written to the report (only the label, track ids and plug-in names).
"""
import argparse, gzip, json, math, os, struct, sys, time
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import REPO, Session, launch_args  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "plugin-freeze")
DEVICE_ON = 0xFFFFFF00  # core.project.params.device_on


def headless_launch(binary, home, env_extra=None, args=()):
    p, m, folder = launch_args(binary, home, ["--headless", *[x for x in args if x != "--headless"]], env_extra)
    usertest_lib._last_mcp = m
    # Session wants (proc, port, folder); the port is in the Mcp url
    return p, int(m.url.rsplit(":", 1)[1].split("/")[0]), folder


usertest_lib.launch = headless_launch  # Session.__enter__ launches through this


# ---------------------------------------------------------------- the set, read as a file

def u32(v):
    return int(v) & 0xFFFFFFFF


def fourcc(n):
    n = u32(n)
    return "".join(chr(c) if 0x20 <= c < 0x7F else "?" for c in n.to_bytes(4, "big"))


def live_plugins(path):
    """Every VST3/AU/VST2 device of the set: format, uid (3DAW's form), name, on, its parameters
    {id: (name, manual)} and which parameter ids (and on/off) are automated."""
    root = ET.fromstring(gzip.open(path).read())
    out = []
    owners = list(root.iter("AudioTrack")) + list(root.iter("MidiTrack")) + list(root.iter("GroupTrack")) + list(root.iter("ReturnTrack")) + list(root.iter("MainTrack"))
    for tr in owners:
        envs = {}
        for e in tr.findall("AutomationEnvelopes/Envelopes/AutomationEnvelope"):
            pid = e.find("EnvelopeTarget/PointeeId")
            ev = e.find("Automation/Events")
            if pid is not None and ev is not None and len([x for x in ev if float(x.get("Time", "0")) > -63072000 + 1]) > 0:
                envs[pid.get("Value")] = len(ev)
        devs = tr.find("DeviceChain/DeviceChain/Devices")
        if devs is None:
            continue
        for d in devs:
            if d.tag not in ("PluginDevice", "AuPluginDevice"):
                continue
            info = d.find("PluginDesc/*")
            if info is None:
                continue
            fmt = {"Vst3PluginInfo": "vst3", "AuPluginInfo": "au", "VstPluginInfo": "vst2"}.get(info.tag, "?")
            name = (info.find("Name") if info.find("Name") is not None else info.find("PlugName"))
            name = name.get("Value") if name is not None else ""
            uid = ""
            if fmt == "vst3":
                f = [info.find(f"Preset/Vst3Preset/Uid/Fields.{i}") for i in range(4)]
                if all(x is not None for x in f):
                    uid = "".join(f"{u32(x.get('Value')):08X}" for x in f)
                n2 = info.find("Preset/Vst3Preset/Name")
                if not name and n2 is not None:
                    name = n2.get("Value")
            elif fmt == "au":
                uid = ":".join(fourcc(info.find(k).get("Value")) for k in ("ComponentType", "ComponentSubType", "ComponentManufacturer"))
            on = d.find("On/Manual")
            on_t = d.find("On/AutomationTarget")
            params, automated = {}, set()
            for p in d.findall("ParameterList/*"):
                pid, pn, man, at = p.find("ParameterId"), p.find("ParameterName"), p.find("ParameterValue/Manual"), p.find("ParameterValue/AutomationTarget")
                if pid is None:
                    continue
                i = u32(pid.get("Value"))
                params[i] = (pn.get("Value") if pn is not None else "", float(man.get("Value")) if man is not None and man.get("Value") not in ("true", "false") else None)
                if at is not None and at.get("Id") in envs:
                    automated.add(i)
            out.append({"format": fmt, "uid": uid, "name": name, "on": on is None or on.get("Value") != "false",
                        "on_automated": on_t is not None and on_t.get("Id") in envs, "params": params, "automated": automated})
    return out


# ---------------------------------------------------------------- audio

def read_wav_f32(path):
    b = open(path, "rb").read()
    assert b[:4] == b"RIFF" and b[8:12] == b"WAVE", path
    i, fmt, data = 12, None, None
    while i + 8 <= len(b):
        cid, n = b[i:i + 4], struct.unpack("<I", b[i + 4:i + 8])[0]
        if cid == b"fmt ":
            fmt = struct.unpack("<HHIIHH", b[i + 8:i + 24])
        elif cid == b"data":
            data = b[i + 8:i + 8 + n]
        i += 8 + n + (n & 1)
    tag, ch, rate, _, _, bits = fmt
    assert bits == 32 and tag in (3, 0xFFFE), (path, fmt)
    v = struct.unpack(f"<{len(data) // 4}f", data)
    return [v[c::ch] for c in range(ch)], rate


def null_db(a, b):
    n = max(len(a[0]), len(b[0]))
    worst, peak = 0.0, 0.0
    for c in range(min(len(a), len(b))):
        x, y = a[c], b[c]
        for k in range(n):
            p = x[k] if k < len(x) else 0.0
            q = y[k] if k < len(y) else 0.0
            d = abs(p - q)
            if d > worst:
                worst = d
            if abs(p) > peak:
                peak = abs(p)
    return (-math.inf if worst == 0 else 20 * math.log10(worst)), (20 * math.log10(peak) if peak > 0 else -math.inf), len(a[0]) == len(b[0])


def fmt_db(x):
    return "−inf (bit-identical)" if x == -math.inf else f"{x:.1f} dBFS"


# ---------------------------------------------------------------- the test

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("als")
    ap.add_argument("--label", default="P6")
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    a = ap.parse_args()
    live = live_plugins(a.als)
    findings, notes = [], []
    with Session("plugin-freeze", OUT, binary=a.binary) as S:
        sc = S.scratch
        proj = os.path.join(sc, f"{a.label}.3daw")
        stems = os.path.join(sc, "stems")

        def stem(tag, tid):
            d = os.path.join(stems, tag)
            S.call("export_stems", dir=d, tracks=[tid], post_fader=False, format="wav32f", dither=False)
            f = [x for x in os.listdir(d) if x.endswith(".wav")]
            return read_wav_f32(os.path.join(d, f[0]))[0]

        def project():
            return S.call("project_get")

        def plugin_devices(p):
            for t in p["tracks"]:
                for d in t["devices"]:
                    if d["kind"] == "plugin":
                        yield t, d

        # ---- 1. open the set
        t0 = time.time()
        rep = S.call("project_open_als", path=a.als, folder=proj)
        S.data["open_seconds"] = round(time.time() - t0, 2)
        c = rep.get("counts", rep)
        S.data["import_counts"] = {k: c.get(k) for k in ("plugins_imported", "plugin_states", "plugin_state_errors", "vst2_replaced", "vst2_defaults", "plugin_automation_imported", "plugin_on_automation", "plugin_automation_unmapped", "automated_params")}
        S.data["report_lines"] = [l for l in rep.get("lines", rep.get("skipped", [])) if "plug-in" in l or "VST" in l or "automation" in l]
        n_live = sum(1 for x in live if x["format"] in ("vst3", "au", "vst2"))
        S.check("open", "plugins.imported", c.get("plugins_imported", 0) == n_live, f"{c.get('plugins_imported')} of {n_live} plug-in devices in the set")
        S.check("open", "plugins.states", c.get("plugin_states", 0) >= sum(1 for x in live if x["format"] in ("vst3", "au")) and c.get("plugin_state_errors", 1) == 0,
                f"{c.get('plugin_states')} saved states, {c.get('plugin_state_errors')} unreadable")
        want_auto = sum(len(x["automated"]) for x in live if x["format"] in ("vst3", "au"))
        want_on = sum(1 for x in live if x["on_automated"])
        S.check("open", "automation.lanes", c.get("plugin_automation_imported") == want_auto and c.get("plugin_on_automation") == want_on,
                f"{c.get('plugin_automation_imported')} parameter lanes (set: {want_auto}), {c.get('plugin_on_automation')} on/off lanes (set: {want_on}), {c.get('plugin_automation_unmapped')} VST2-twin envelopes reported")
        S.flush(4096)
        time.sleep(1.5)  # plug-ins load as the graph compiles
        p = project()
        devs = list(plugin_devices(p))
        S.data["plugins"] = [{"track": t["id"], "device": d["id"], "format": d["plugin"]["format"], "uid": d["plugin"]["uid"], "name": d["plugin"]["name"], "state": bool(d["plugin"]["state_path"]), "bypass": d["bypass"]} for t, d in devs]

        # loaded plug-ins: their parameters (ids, names, current values)
        loaded = {}
        for _, d in devs:
            uid = d["plugin"]["uid"]
            if uid in loaded:
                continue
            try:
                sug = S.call("panel_suggest", uid=uid)
                loaded[uid] = {q["id"]: q for g in sug["groups"] for q in g["params"]}
            except Exception as e:
                loaded[uid] = None
                findings.append(f"{d['plugin']['name']} ({d['plugin']['format']}) did not load: {e}")
        S.check("open", "plugins.loaded", all(v is not None for v in loaded.values()), ", ".join(f"{k}: {'loaded, ' + str(len(v)) + ' params' if v else 'NOT loaded'}" for k, v in loaded.items()))
        log = open(os.path.join(S.home, "app.log"), errors="replace").read()
        S.check("open", "plugins.no_rejected_state", "not restored" not in log, "no plug-in refused its saved settings" if "not restored" not in log else [l for l in log.splitlines() if "not restored" in l][:3])

        # lanes: each plug-in lane's parameter id exists in the loaded plug-in, under Live's name
        names_live = {}
        for x in live:
            if x["uid"]:
                names_live.setdefault(x["uid"], {}).update({k: v[0] for k, v in x["params"].items()})
        lane_rows, bad = [], []
        for t in p["tracks"]:
            dev_by_id = {d["id"]: d for d in t["devices"]}
            for ln in t["auto_lanes"]:
                d = dev_by_id.get(ln["addr"]["owner"])
                if d is None or d["kind"] != "plugin":
                    continue
                uid, pid = d["plugin"]["uid"], ln["addr"]["param"]
                npts = sum(1 for q in t["auto_points"] if q["lane"] == ln["id"])
                if pid == DEVICE_ON:
                    lane_rows.append(f"{d['plugin']['name']}: on/off, {npts} points")
                    continue
                lp = loaded.get(uid) or {}
                got = lp.get(pid, {}).get("name")
                want = names_live.get(uid, {}).get(pid)
                ok = got is not None and (want is None or got.strip().lower() == want.strip().lower())
                lane_rows.append(f"{d['plugin']['name']}: id {pid} = {got!r} (Live: {want!r}), {npts} points")
                if not ok:
                    bad.append(lane_rows[-1])
        S.data["lanes"] = lane_rows
        S.check("open", "automation.ids_match_plugin", len(lane_rows) > 0 and not bad, "; ".join(lane_rows) if not bad else "mismatched: " + "; ".join(bad))

        # ---- 2. freeze the plug-in track with the most automation
        def auto_count(t):
            ids = {d["id"] for d in t["devices"] if d["kind"] == "plugin"}
            return sum(1 for ln in t["auto_lanes"] if ln["addr"]["owner"] in ids)
        cands = sorted([t for t in p["tracks"] if t.get("role", "normal") == "normal" and any(d["kind"] == "plugin" for d in t["devices"]) and (t["clips"] or t.get("midi_clips"))], key=auto_count, reverse=True)
        if not S.check("freeze", "candidate", bool(cands), f"{len(cands)} plug-in tracks with clips"):
            return S.write_report("D130 plug-in freeze", "", findings)
        T = cands[0]
        tid = T["id"]
        S.data["frozen_track"] = {"id": tid, "plugins": [d["plugin"]["name"] for d in T["devices"] if d["kind"] == "plugin"], "plugin_lanes": auto_count(T)}
        live_a = stem("live-a", tid)
        live_b = stem("live-b", tid)
        # the saved settings are what plays: each plug-in track with its plug-ins' states removed
        # (their defaults) against the imported one. Live lists only the parameters the user
        # configured (`ParameterList`), so the full state can only be judged by the sound
        rows, differs, exact = [], 0, True
        for Tc in cands:
            pdevs = [d for d in Tc["devices"] if d["kind"] == "plugin" and d["plugin"]["state_path"]]
            if not pdevs:
                continue
            ref = live_a if Tc["id"] == tid else stem(f"state-{Tc['id']}", Tc["id"])
            for d in pdevs:
                S.call("plugin_set_state", device=d["id"], state_path="")
            S.flush(4096)
            dflt = stem(f"defaults-{Tc['id']}", Tc["id"])
            for _ in pdevs:
                S.call("project_undo")
            S.flush(4096)
            back = stem(f"restored-{Tc['id']}", Tc["id"])
            nd, _, _ = null_db(ref, dflt)
            nb, _, _ = null_db(ref, back)
            differs += nd > -60
            exact = exact and nb == -math.inf
            rows.append(f"track {Tc['id']} ({', '.join(d['plugin']['name'] + ' ' + d['plugin']['format'] for d in pdevs)}): saved vs defaults {fmt_db(nd)}, put back {fmt_db(nb)}")
        S.data["state_ab"] = rows
        S.check("open", "state.applied", differs > 0 and exact, "; ".join(rows))
        if differs < len(rows):
            findings.append(f"{len(rows) - differs} of {len(rows)} plug-in tracks sound the same with their plug-ins' defaults (Live's saved preset is the plug-in's default, the automation does the work there).")
        t0 = time.time()
        fr = S.call("track_freeze", track=tid)
        S.data["freeze_seconds"] = round(time.time() - t0, 2)
        p = project()
        Tf = next(t for t in p["tracks"] if t["id"] == tid)
        media = Tf["freeze"]["media"]
        mrow = next((m for m in p["media"] if m["id"] == media), None)
        S.check("freeze", "frozen", media != 0 and mrow is not None, f"media {media}: {mrow and mrow['path']}, {fr.get('frames') if isinstance(fr, dict) else fr} frames")
        S.check("freeze", "devices_kept", len(Tf["devices"]) == len(T["devices"]), f"{len(Tf['devices'])} devices still on the track (settings kept)")
        frozen_stem = stem("frozen", tid)
        det, pk, _ = null_db(live_a, live_b)
        nul, _, same_len = null_db(live_a, frozen_stem)
        S.data["null"] = {"live_vs_live": det, "live_vs_frozen": nul, "peak": pk}
        S.check("freeze", "render_equals_live", nul <= max(det, -96.0) + 0.5,
                f"frozen vs live: {fmt_db(nul)} (two live renders differ by {fmt_db(det)}; stem peak {pk:.1f} dBFS)")
        if det > -math.inf:
            findings.append(f"The plug-ins on the frozen track do not render the same twice (two offline renders differ by {fmt_db(det)}): exactly why D130 keeps the freeze as media instead of rendering it again.")
        S.ab("Frozen track against live processing",
             {"label": "live (plug-ins process)", "steps": ["export stem"], "seconds": None, "correct": True},
             {"label": "frozen (media plays)", "steps": ["track_freeze", "export stem"], "seconds": S.data["freeze_seconds"], "correct": nul <= max(det, -96.0) + 0.5},
             "The frozen audio is the track's live sound; it is kept as media, so it plays the same however the plug-ins behave later.",
             {"frozen vs live": fmt_db(nul), "live vs live": fmt_db(det)})
        # headless has no window (ui_* tools answer Unsupported): the track menu and the iced
        # lane are covered by src/ui/ctx_menu_test.zig ("D130: …")

        # ---- 3. save, reopen
        S.call("project_save", path=proj)
        S.call("project_open", path=proj)
        time.sleep(1.0)
        p = project()
        Tr = next(t for t in p["tracks"] if t["id"] == tid)
        mrow = next((m for m in p["media"] if m["id"] == Tr["freeze"]["media"]), None)
        on_disk = mrow is not None and os.path.isfile(os.path.join(proj, mrow["path"]))
        S.check("reopen", "still_frozen", Tr["freeze"]["media"] == media and on_disk, f"media {Tr['freeze']['media']} at {mrow and mrow['path']} ({'in the project folder' if on_disk else 'MISSING'})")
        again = stem("reopened", tid)
        nr, _, _ = null_db(frozen_stem, again)
        S.check("reopen", "frozen_audio_kept", nr == -math.inf, f"after save and reopen vs before: {fmt_db(nr)}")

        # ---- 4. unfreeze, undo, redo
        S.call("track_unfreeze", track=tid)
        p = project()
        S.check("history", "unfreeze", next(t for t in p["tracks"] if t["id"] == tid)["freeze"]["media"] == 0, "live processing again")
        S.call("project_undo")
        p = project()
        S.check("history", "undo_refreezes", next(t for t in p["tracks"] if t["id"] == tid)["freeze"]["media"] == media, "undo: frozen again with the same media (kept in the history)")
        S.call("project_redo")
        S.call("project_undo")

        # ---- 5. flatten (a second plug-in track if there is one, else this one)
        T2 = cands[1] if len(cands) > 1 else T
        if T2["id"] != tid:
            S.call("track_freeze", track=T2["id"])
        S.call("track_flatten", track=T2["id"])
        p = project()
        Tl = next(t for t in p["tracks"] if t["id"] == T2["id"])
        S.check("flatten", "devices_replaced", not Tl["devices"] and len([c_ for c_ in Tl["clips"] if c_.get("lane", 0) == 0]) >= 1 and Tl["freeze"]["media"] == 0,
                f"{len(Tl['devices'])} devices, {len(Tl['clips'])} clip(s) on the track (the frozen audio as one main-lane clip; take-lane clips stay)")
        S.call("project_undo")
        p = project()
        S.check("flatten", "undo_restores", len(next(t for t in p["tracks"] if t["id"] == T2["id"])["devices"]) == len(T2["devices"]), "undo: devices and clips back")

        crashes = sorted(usertest_lib.crash_reports() - S.crashes0)
        S.check("harness", "no_new_crash_reports", not [x for x in crashes if "3daw-" in os.path.basename(x) and "plughost" not in x], f"{len(crashes)} new crash reports")

    plug_list = sorted({f"{d['name']} ({d['format'].upper()})" for d in S.data.get("plugins", [])})
    intro = (f"Set **{a.label}** (a scratch copy of one of Jorik's Live sets, read as a file; Live was not used). "
             f"Installed plug-ins it uses: {', '.join(plug_list) or 'none'}. Headless 3DAW (`--headless --no-audio`), the machine's cached plug-in catalog (no scan). "
             "VST2 devices load as their installed VST3/AU twin (by name); their parameter automation cannot be mapped (VST2 indices are not the twin's ids) and is reported, on/off still imports.")
    notes += [f"Import report: {S.data.get('import_counts')}", f"Lanes: {'; '.join(S.data.get('lanes', []))}"]
    return S.write_report("D130 plug-in freeze and .als plug-in state/automation", intro, findings, notes)


if __name__ == "__main__":
    sys.exit(main())
