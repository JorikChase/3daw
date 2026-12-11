#!/usr/bin/env python3
"""D130 user test: third-party plug-ins go back to Ableton Live (.als export) as Live stores them
(scripts/usertest_als_plugin_export.py).

Part 1 (this script, headless 3DAW: `--headless --no-audio`, scratch HOME, the machine's cached
plug-in catalog; no window, nothing comes to the front; Ableton Live is not touched):

  1. Open a scratch copy of a Live set (project_open_als); the plug-ins load with their state.
  2. Export it again (project_export_als) and compare, element by element, every plug-in device
     of the two sets (identity, preset/state, parameter list, on/off, window, browser source)
     and the envelopes that automate them. Ids Live regenerates are not compared: pointee ids
     are matched by where they are used, event/list ids are ignored, values compare as f32.
     State chunks are compared as bytes after decoding (Live may store them zipped).
  3. Freeze the plug-in track with the most automation and export again: the track goes to Live
     unfrozen (its devices and automation play), its frozen file on a take lane "3DAW freeze"
     (Live's own frozen layout is not written: a guessed one crashed Live).

Part 2 is done in Live by hand through LiveBridge (background only, scratch copies only) and
recorded as JSON; `--live live.json` merges it into the report:
  {"checks": [{"step", "id", "pass", "detail"}], "data": {...}, "findings": [...]}

    zig build -Doptimize=ReleaseFast
    python3 scripts/usertest_als_plugin_export.py /scratch/copy/of/set.als --work /scratch/dir [--label P6]
    python3 scripts/usertest_als_plugin_export.py --report-only --work /scratch/dir --live /scratch/dir/live.json

Writes docs/tests/als-plugin-export/ (report.md, results.json). Set and track names are not
written to the report (only the label, track ids and plug-in names).
"""
import argparse, gzip, json, os, shutil, struct, sys, time, zlib
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import REPO, Session, launch_args  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "als-plugin-export")
DEVICE_ON = 0xFFFFFF00
PLUGIN_TAGS = ("PluginDevice", "AuPluginDevice")
STATE_TAGS = ("ProcessorState", "ControllerState", "Buffer")


def headless_launch(binary, home, env_extra=None, args=()):
    p, m, folder = launch_args(binary, home, ["--headless", *[x for x in args if x != "--headless"]], env_extra)
    usertest_lib._last_mcp = m
    return p, int(m.url.rsplit(":", 1)[1].split("/")[0]), folder


usertest_lib.launch = headless_launch


# ---------------------------------------------------------------- the sets, read as files

def load(path):
    return ET.fromstring(gzip.open(path).read())


def owners(root):
    """Tracks in set order (Main last), each with its top-level plug-in devices and envelopes."""
    ls = root.find("LiveSet")
    out = []
    for tr in list(ls.find("Tracks")) + [ls.find("MainTrack")]:
        devs = tr.find("DeviceChain/DeviceChain/Devices")
        plugs = [d for d in (devs if devs is not None else []) if d.tag in PLUGIN_TAGS]
        envs = tr.findall("AutomationEnvelopes/Envelopes/AutomationEnvelope")
        out.append({"tag": tr.tag, "plugins": plugs, "envs": envs})
    return out


def is_pointee(tag):
    return tag.endswith("Target") or tag == "Pointee" or tag.startswith("ControllerTargets.")


def blob(hex_text):
    """Live's hex chunk → bytes (inflating its `#zip#` wrapper)."""
    b = bytes.fromhex("".join((hex_text or "").split()))
    if b.startswith(b"#zip#"):
        b = zlib.decompress(b[5:].lstrip(b"\0"))
    return b


def canon(el, ids, depth=0, states=None):
    """Comparable text of an element: pointee ids → order of first use, other ids dropped,
    event values as f32, view state skipped; state chunks collected in `states` (by tag)."""
    if el.tag == "AutomationTransformViewState":
        return []
    a = [el.tag]
    for k in ("Id", "Value", "Time"):
        v = el.get(k)
        if v is None:
            continue
        if k == "Id":
            if is_pointee(el.tag):
                ids.setdefault(v, len(ids))
                a.append(f"Id=#{ids[v]}")
        elif el.tag == "PointeeId":
            a.append(f"->#{ids[v]}" if v in ids else f"->?{v}")
        elif el.tag.endswith("Event") and v not in ("true", "false"):
            a.append(f"{k}={struct.unpack('<f', struct.pack('<f', float(v)))[0]!r}")
        else:
            a.append(f"{k}={v}")
    txt = "".join((el.text or "").split())
    if txt:
        if states is not None and el.tag in STATE_TAGS:
            states.append((el.tag, blob(txt)))
            txt = "<state>"
        a.append(txt)
    out = [" " * depth + " ".join(a)]
    kids = list(el)
    if el.tag == "Events" and kids and float(kids[0].get("Time", "0")) < -1e7:
        # Live's default event (the value before the first breakpoint) never plays when a
        # breakpoint at or before 0 follows (the import drops it then); else it is the value at 0
        if len(kids) > 1 and float(kids[1].get("Time", "0")) <= 0:
            kids = kids[1:]
        else:
            d = ET.Element(kids[0].tag, dict(kids[0].attrib, Time="0"))
            kids = [d] + kids[1:]
    for c in kids:
        out += canon(c, ids, depth + 1, states)
    return out


def plugin_info(d):
    info = d.find("PluginDesc/*")
    name = info.find("Name") if info.find("Name") is not None else info.find("PlugName")
    fmt = {"Vst3PluginInfo": "VST3", "AuPluginInfo": "AU", "VstPluginInfo": "VST2"}.get(info.tag, "?")
    return f"{name.get('Value') if name is not None else '?'} ({fmt})"


def diff_sets(a_path, b_path):
    """Per plug-in device: element equal (states aside), states equal, envelopes equal."""
    A, B = owners(load(a_path)), owners(load(b_path))
    rows = []
    for ta, tb in zip(A, B):
        ia, ib = {}, {}
        for k, (da, db) in enumerate(zip(ta["plugins"], tb["plugins"])):
            sa, sb = [], []
            ca, cb = canon(da, ia, states=sa), canon(db, ib, states=sb)
            first = next((i for i, (x, y) in enumerate(zip(ca, cb)) if x != y), None)
            if first is None and len(ca) != len(cb):
                first = min(len(ca), len(cb))
            rows.append({"device": plugin_info(da), "exported_as": plugin_info(db), "lines": len(ca),
                         "element_equal": first is None,
                         "first_difference": None if first is None else [ca[first] if first < len(ca) else "<end>", cb[first] if first < len(cb) else "<end>"],
                         "states_equal": sa == sb, "state_bytes": [len(x[1]) for x in sa], "state_bytes_exported": [len(x[1]) for x in sb]})
        if len(ta["plugins"]) != len(tb["plugins"]):
            rows.append({"device": f"{len(ta['plugins'])} vs {len(tb['plugins'])} plug-ins on a {ta['tag']}", "element_equal": False, "states_equal": False})
        # envelopes aimed at the plug-ins (their targets are in the id maps by now)
        ea = sorted("\n".join(canon(e, ia)) for e in ta["envs"] if e.find("EnvelopeTarget/PointeeId").get("Value") in ia)
        eb = sorted("\n".join(canon(e, ib)) for e in tb["envs"] if e.find("EnvelopeTarget/PointeeId").get("Value") in ib)
        if ea or eb:
            pts = [sum(1 for _ in e.iter() if _.tag.endswith("Event")) for e in ta["envs"] if e.find("EnvelopeTarget/PointeeId").get("Value") in ia]
            rows.append({"envelopes_of": ta["tag"], "count": [len(ea), len(eb)], "events": pts, "envelopes_equal": ea == eb})
    return rows


def frozen_track(path, n):
    """The n-th track of a set: Freeze flag, freeze-sequencer clips, the "3DAW freeze" take
    lane's clips (their files), devices."""
    tr = list(load(path).find("LiveSet/Tracks"))[n]
    fs = tr.find("DeviceChain/FreezeSequencer/Sample/ArrangerAutomation/Events")
    lane = [ln for ln in tr.findall("TakeLanes/TakeLanes/TakeLane") if ln.find("Name").get("Value") == "3DAW freeze"]
    clips = [(c.get("Time"), c.find("SampleRef/FileRef/Path").get("Value")) for ln in lane for c in ln.findall("ClipAutomation/Events/AudioClip")]
    devs = tr.find("DeviceChain/DeviceChain/Devices")
    return {"freeze": tr.find("Freeze").get("Value"), "freeze_clips": len(fs) if fs is not None else 0, "clips": clips, "devices": [d.tag for d in devs]}


# ---------------------------------------------------------------- part 1

def part1(a):
    work = os.path.abspath(a.work)
    os.makedirs(os.path.join(work, "export"), exist_ok=True)
    proj = os.path.join(work, f"{a.label}.3daw")
    exp = os.path.join(work, "export", f"{a.label}-3daw.als")
    exp_frozen = os.path.join(work, "export", f"{a.label}-3daw-frozen.als")
    findings = []
    with Session("als-plugin-export", OUT, binary=a.binary) as S:
        rep = S.call("project_open_als", path=a.als, folder=proj)
        c = rep.get("counts", rep)
        S.data["import_counts"] = {k: c.get(k) for k in ("plugins_imported", "plugin_states", "plugin_state_errors", "vst2_replaced", "plugin_automation_imported", "plugin_on_automation", "plugin_automation_unmapped")}
        S.flush(4096)
        time.sleep(2.0)  # plug-ins load as the graph compiles
        p = S.call("project_get")
        devs = [(t, d) for t in p["tracks"] for d in t["devices"] if d["kind"] == "plugin"]
        S.data["plugins"] = [{"track": t["id"], "format": d["plugin"]["format"], "name": d["plugin"]["name"], "origin": bool(d["plugin"].get("origin"))} for t, d in devs]
        S.check("open", "plugins.origin_kept", devs and all(d["plugin"].get("origin") for _, d in devs),
                f"{sum(1 for _, d in devs if d['plugin'].get('origin'))} of {len(devs)} plug-ins keep the Live device they came from")
        states0 = {d["id"]: d["plugin"]["state_path"] for _, d in devs}

        # ---- 2. export, compare
        t0 = time.time()
        er = S.call("project_export_als", path=exp)
        S.data["export_seconds"] = round(time.time() - t0, 2)
        S.data["export_lines"] = er.get("lines", er.get("not_exported", []))
        S.data["export"] = {k: v for k, v in er.items() if k not in ("lines", "not_exported", "path")}
        p = S.call("project_get")
        changed = [d["plugin"]["name"] for t in p["tracks"] for d in t["devices"] if d["kind"] == "plugin" and d["plugin"]["state_path"] != states0.get(d["id"])]
        S.data["states_saved_differently"] = changed
        if changed:
            findings.append(f"Saving before the export re-read {len(changed)} of {len(devs)} plug-in states from the running plug-ins and they differ in bytes from what was loaded ({', '.join(changed)}): those devices carry the plug-in's current state (re-serialised), not Live's original chunk.")
        rows = diff_sets(a.als, exp)
        S.data["diff"] = rows
        dev_rows = [r for r in rows if "device" in r]
        env_rows = [r for r in rows if "envelopes_of" in r]
        S.check("export", "plugins.elements_equivalent", dev_rows and all(r["element_equal"] for r in dev_rows),
                "; ".join(f"{r['device']} → {r.get('exported_as')}: {'same' if r['element_equal'] else 'differs at ' + str(r.get('first_difference'))} ({r.get('lines')} elements)" for r in dev_rows))
        S.check("export", "plugins.states_equal", dev_rows and all(r["states_equal"] for r in dev_rows),
                "; ".join(f"{r['device']}: {'same bytes' if r['states_equal'] else 'differ'} ({r.get('state_bytes')} → {r.get('state_bytes_exported')})" for r in dev_rows))
        S.check("export", "automation.envelopes_equivalent", env_rows and all(r["envelopes_equal"] for r in env_rows),
                "; ".join(f"{r['envelopes_of']}: {r['count'][0]} → {r['count'][1]} envelopes ({r['events']} events), {'same' if r['envelopes_equal'] else 'DIFFER'}" for r in env_rows))
        lost = [l for l in S.data["export_lines"] if "automation" in l or "plug" in l.lower() or "VST" in l]
        S.check("export", "nothing_plugin_reported_lost", not lost, "; ".join(lost) or "no plug-in or automation line in the export report")

        # ---- 3. frozen track
        def auto_count(t):
            ids = {d["id"] for d in t["devices"] if d["kind"] == "plugin"}
            return sum(1 for ln in t["auto_lanes"] if ln["addr"]["owner"] in ids)
        cands = sorted([t for t in p["tracks"] if t.get("role", "normal") == "normal" and any(d["kind"] == "plugin" for d in t["devices"]) and t["clips"]], key=auto_count, reverse=True)
        T = cands[0]
        S.call("track_freeze", track=T["id"])
        S.call("project_export_als", path=exp_frozen)
        order = [t["id"] for t in p["tracks"] if t.get("role", "normal") in ("normal", "group")]
        # Live's order: groups and their tracks depth-first, returns after (the exporter's order)
        root = load(exp_frozen)
        names = [tr.find("Name/EffectiveName").get("Value") for tr in root.find("LiveSet/Tracks")]
        n = names.index(T["name"])
        fz = frozen_track(exp_frozen, n)
        media = S.call("project_get")
        S.data["frozen"] = {"track": T["id"], "freeze": fz["freeze"], "clips": len(fz["clips"]), "devices": fz["devices"]}
        S.data["frozen_track_index"] = n
        ok = fz["freeze"] == "false" and fz["freeze_clips"] == 0 and len(fz["clips"]) == 1 and os.path.isfile(fz["clips"][0][1]) and any(x in PLUGIN_TAGS for x in fz["devices"])
        S.check("freeze", "frozen_audio_in_set", ok, f"track {T['id']}: written unfrozen (Freeze={fz['freeze']}, {fz['freeze_clips']} freeze-sequencer clips), devices {fz['devices']}, take lane '3DAW freeze' with {len(fz['clips'])} clip at beat {[x[0] for x in fz['clips']]} (file {'on disk' if fz['clips'] and os.path.isfile(fz['clips'][0][1]) else 'MISSING'})")
        S.call("track_unfreeze", track=T["id"])
        crashes = sorted(usertest_lib.crash_reports() - S.crashes0)
        S.check("harness", "no_new_crash_reports", not [x for x in crashes if "3daw-" in os.path.basename(x) and "plughost" not in x], f"{len(crashes)} new crash reports")
        json.dump({"rows": S.rows, "data": S.data, "findings": findings, "abs": S.abs}, open(os.path.join(work, "part1.json"), "w"), indent=1, default=str)
    return 0


# ---------------------------------------------------------------- report

def report(a):
    work = os.path.abspath(a.work)
    p1 = json.load(open(os.path.join(work, "part1.json")))
    S = Session("als-plugin-export", OUT, binary=a.binary)
    os.makedirs(OUT, exist_ok=True)
    S.rows, S.data, S.abs = p1["rows"], p1["data"], p1.get("abs", [])
    findings = list(p1["findings"])
    if a.live:
        lv = json.load(open(a.live))
        S.rows += lv["checks"]
        S.data["live"] = lv.get("data", {})
        findings += lv.get("findings", [])
        S.abs += lv.get("abs", [])
    S.data.pop("files", None)
    if isinstance(S.data.get("export"), dict):
        S.data["export"].pop("path", None)
    plugs = sorted({f"{d['name']} ({d['format'].upper()})" for d in S.data.get("plugins", [])})
    intro = (f"Set **{a.label}** (a scratch copy of one of Jorik's Live sets). Part 1: headless 3DAW (`--headless --no-audio`, cached plug-in catalog) opens it and exports it again; the two sets are compared as files. "
             f"Part 2: the exported scratch copy is opened in Ableton Live in the background (`open -g`, LiveBridge; the open set's path checked to be the scratch copy before every command) and compared with the original. Plug-ins: {', '.join(plugs) or 'none'}.")
    notes = [f"Import report: {S.data.get('import_counts')}", f"Export report: {S.data.get('export')}"]
    rc = S.write_report("D130 .als export of third-party plug-ins", intro, findings, notes)
    # headless and LiveBridge: no screenshots
    rp = os.path.join(OUT, "report.md")
    txt = open(rp).read().replace("- `shots/`: one screenshot per step (1440 × 900 at 2×).", "- No screenshots: 3DAW ran headless and Live in the background (numbers come from LiveBridge and the renders).")
    open(rp, "w").write(txt)
    shutil.rmtree(os.path.join(OUT, "shots"), ignore_errors=True)
    return rc


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("als", nargs="?")
    ap.add_argument("--label", default="P6")
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--work", required=True)
    ap.add_argument("--live")
    ap.add_argument("--report-only", action="store_true")
    a = ap.parse_args()
    if not a.report_only:
        part1(a)
    return report(a)


if __name__ == "__main__":
    sys.exit(main())
