#!/usr/bin/env python3
"""R10 experiment: list tracks, clips, devices, automation and warp markers in an Ableton `.als`.

Clean-room (D2): reads only the gzipped XML that Live writes; no Live binaries are inspected.
Stdlib only. Usage:

    python3 -I als_dump.py SET.als [--json] [--notes]
    python3 -I als_dump.py --scan DIR...      # robustness sweep over every .als under DIR

Times in an .als are in beats (quarter notes) unless named *SecTime / *Seconds.
"""
from __future__ import annotations

import argparse
import gzip
import json
import math
import os
import sys
import time
import xml.etree.ElementTree as ET

TRACK_TAGS = ("AudioTrack", "MidiTrack", "GroupTrack", "ReturnTrack")
PLUGIN_TAGS = {"PluginDevice": "VST", "AuPluginDevice": "AU"}
RACK_TAGS = {"AudioEffectGroupDevice", "InstrumentGroupDevice", "MidiEffectGroupDevice", "DrumGroupDevice"}
DEFAULT_EVENT_TIME = -63072000.0  # Live stores the pre-song "default" automation value at this time


def v(el: ET.Element | None, path: str, default=None):
    """Value attribute of a child path, Live's universal <Tag Value="..."/> idiom."""
    if el is None:
        return default
    c = el.find(path)
    return default if c is None else c.get("Value", default)


def fnum(s, default=0.0) -> float:
    try:
        return float(s)
    except (TypeError, ValueError):
        return default


def gain_db(lin) -> float | None:
    x = fnum(lin, -1)
    return None if x <= 0 else round(20 * math.log10(x), 2)


def load(path: str) -> ET.Element:
    with open(path, "rb") as f:
        raw = f.read()
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    return ET.fromstring(raw)


# ---------------------------------------------------------------- automation target index
def index_targets(root: ET.Element) -> dict[str, str]:
    """Map AutomationTarget/ModulationTarget Id -> human path "Track/Device/Param"."""
    out: dict[str, str] = {}

    def walk(el: ET.Element, ctx: list[str], parent: ET.Element | None = None):
        tag = el.tag
        if tag in TRACK_TAGS or tag == "MainTrack":
            ctx = ctx + [v(el, "Name/EffectiveName", tag)]
        elif tag in PLUGIN_TAGS:
            ctx = ctx + [plugin_name(el)]
        elif tag.endswith("Device"):
            ctx = ctx + [v(el, "UserName") or tag]
        for c in el:
            if c.tag in ("AutomationTarget", "ModulationTarget") and c.get("Id"):
                param = v(parent, "ParameterName") if tag == "ParameterValue" and parent is not None else tag
                out[c.get("Id")] = "/".join(ctx + [param or tag]) + ("" if c.tag == "AutomationTarget" else " (mod)")
            else:
                walk(c, ctx, el)

    walk(root.find("LiveSet"), [])
    return out


# ---------------------------------------------------------------- devices
def plugin_name(dev: ET.Element) -> str:
    desc = dev.find("PluginDesc")
    if desc is None or len(desc) == 0:
        return dev.tag
    info = desc[0]
    fmt = {"Vst3PluginInfo": "VST3", "VstPluginInfo": "VST2", "AuPluginInfo": "AU"}.get(info.tag, info.tag)
    nm = v(info, "Name") or v(info, "PlugName") or "?"
    return f"{nm} [{fmt}]"


def devices(chain: ET.Element | None, depth=0) -> list[dict]:
    out = []
    if chain is None:
        return out
    devs = chain.find("Devices")
    if devs is None:
        return out
    for d in devs:
        on = v(d, "On/Manual", "true") == "true"
        item = {
            "type": d.tag,
            "name": plugin_name(d) if d.tag in PLUGIN_TAGS or d.tag.startswith("Plugin") else (v(d, "UserName") or d.tag),
            "on": on,
        }
        if d.tag in RACK_TAGS:
            chains = []
            for br in d.findall("Branches/*"):  # direct chains only; nested racks recurse below
                if br.find("DeviceChain") is not None:
                    inner = br.find("DeviceChain")
                    # rack branch -> DeviceChain -> (AudioToAudioDeviceChain|MidiToAudio...) -> Devices
                    sub = next((x for x in inner if x.find("Devices") is not None), inner)
                    chains.append({"name": v(br, "Name/EffectiveName") or v(br, "Name") or "chain",
                                   "devices": devices(sub, depth + 1)})
            item["chains"] = chains
            item["macros"] = sum(1 for m in d if m.tag.startswith("MacroControls."))
            item["chain_names"] = [c["name"] for c in chains]
        out.append(item)
    return out


# ---------------------------------------------------------------- clips
def clip(c: ET.Element, where: str, with_notes: bool) -> dict:
    d = {
        "where": where,
        "kind": c.tag,
        "name": v(c, "Name", ""),
        "time": fnum(c.get("Time")),
        "start": fnum(v(c, "CurrentStart")),
        "end": fnum(v(c, "CurrentEnd")),
        "loop": v(c, "Loop/LoopOn") == "true",
        "loop_start": fnum(v(c, "Loop/LoopStart")),
        "loop_end": fnum(v(c, "Loop/LoopEnd")),
        "disabled": v(c, "Disabled") == "true",
        "clip_envelopes": len(c.findall("Envelopes/Envelopes/ClipEnvelope")),
    }
    if c.tag == "AudioClip":
        d.update(
            file=v(c, "SampleRef/FileRef/RelativePath") or v(c, "SampleRef/FileRef/Path"),
            sample_rate=int(fnum(v(c, "SampleRef/DefaultSampleRate"))),
            frames=int(fnum(v(c, "SampleRef/DefaultDuration"))),
            warped=v(c, "IsWarped") == "true",
            warp_mode=int(fnum(v(c, "WarpMode"))),
            warp_markers=[(fnum(w.get("SecTime")), fnum(w.get("BeatTime"))) for w in c.findall("WarpMarkers/WarpMarker")],
            gain_db=gain_db(v(c, "SampleVolume")),
            pitch=(fnum(v(c, "PitchCoarse")), fnum(v(c, "PitchFine"))),
            fades=(fnum(v(c, "Fades/FadeInLength")), fnum(v(c, "Fades/FadeOutLength"))),
        )
    else:
        notes = []
        for kt in c.findall("Notes/KeyTracks/KeyTrack"):
            key = int(fnum(v(kt, "MidiKey")))
            for n in kt.findall("Notes/MidiNoteEvent"):
                notes.append({"key": key, "t": fnum(n.get("Time")), "dur": fnum(n.get("Duration")),
                              "vel": fnum(n.get("Velocity")), "prob": fnum(n.get("Probability"), 1.0),
                              "on": n.get("IsEnabled", "true") == "true"})
        notes.sort(key=lambda n: (n["t"], n["key"]))
        d["note_count"] = len(notes)
        d["mpe_events"] = len(c.findall("Notes/PerNoteEventStore/EventLists/PerNoteEventList"))
        if with_notes:
            d["notes"] = notes
    return d


def clips(track: ET.Element, with_notes: bool) -> list[dict]:
    out = []
    ms = track.find("DeviceChain/MainSequencer")
    if ms is None:
        return out
    # Arrangement: AudioTrack -> MainSequencer/Sample/ArrangerAutomation/Events
    #              MidiTrack  -> MainSequencer/ClipTimeable/ArrangerAutomation/Events
    for ev in ms.findall("*/ArrangerAutomation/Events"):
        for c in ev:
            if c.tag in ("AudioClip", "MidiClip"):
                out.append(clip(c, "arrangement", with_notes))
    for i, lane in enumerate(track.findall("TakeLanes/TakeLanes/TakeLane")):
        for c in lane.findall("ClipAutomation/Events/*"):
            out.append(clip(c, f"take[{i}]", with_notes))
    for i, slot in enumerate(ms.findall("ClipSlotList/ClipSlot")):
        for c in slot.findall("ClipSlot/Value/*"):
            out.append(clip(c, f"session[{i}]", with_notes))
    return out


# ---------------------------------------------------------------- automation
def automation(track: ET.Element, targets: dict[str, str]) -> list[dict]:
    out = []
    for env in track.findall("AutomationEnvelopes/Envelopes/AutomationEnvelope"):
        pid = v(env, "EnvelopeTarget/PointeeId")
        evs = [e for e in env.find("Automation/Events") if fnum(e.get("Time")) > DEFAULT_EVENT_TIME]
        kinds = sorted({e.tag for e in env.find("Automation/Events")})
        out.append({"target": targets.get(pid, f"#{pid}"), "points": len(evs), "kinds": kinds,
                    "span": (fnum(evs[0].get("Time")), fnum(evs[-1].get("Time"))) if evs else None})
    return out


# ---------------------------------------------------------------- set
def parse(path: str, with_notes=False) -> dict:
    root = load(path)
    ls = root.find("LiveSet")
    targets = index_targets(root)
    main = ls.find("MainTrack") if ls.find("MainTrack") is not None else ls.find("MasterTrack")  # MasterTrack in Live <= 11
    tempo_el = main.find("DeviceChain/Mixer/Tempo")
    ts_ev = main.find("AutomationEnvelopes")  # time sig lives as EnumEvent 201 == 4/4 (index encoding)
    tracks = []
    by_id = {}
    for t in ls.find("Tracks"):
        mixer = t.find("DeviceChain/Mixer")
        tr = {
            "id": t.get("Id"),
            "type": t.tag,
            "name": v(t, "Name/EffectiveName"),
            "color": int(fnum(v(t, "Color"))),
            "group": v(t, "TrackGroupId", "-1"),
            "volume_db": gain_db(v(mixer, "Volume/Manual")),
            "pan": fnum(v(mixer, "Pan/Manual")),
            "on": v(mixer, "Speaker/Manual", "true") == "true",
            "sends_db": [gain_db(v(s, "Send/Manual")) for s in mixer.findall("Sends/TrackSendHolder")] if mixer is not None else [],
            "output": v(t, "DeviceChain/AudioOutputRouting/Target"),
            "frozen": v(t, "Freeze") == "true",
            "devices": devices(t.find("DeviceChain/DeviceChain")),
            "clips": clips(t, with_notes),
            "automation": automation(t, targets),
            "take_lanes": len(t.findall("TakeLanes/TakeLanes/TakeLane")),
        }
        tracks.append(tr)
        by_id[tr["id"]] = tr
    for tr in tracks:
        g = by_id.get(tr["group"])
        tr["group_name"] = g["name"] if g else None
    main_info = {
        "devices": devices(main.find("DeviceChain/DeviceChain")),
        "automation": automation(main, targets),
        "volume_db": gain_db(v(main, "DeviceChain/Mixer/Volume/Manual")),
    }
    return {
        "file": os.path.basename(path),
        "creator": root.get("Creator"),
        "schema": f'{root.get("MajorVersion")}/{root.get("MinorVersion")}',
        "tempo": fnum(v(tempo_el, "Manual")),
        "tempo_automated": any(a["points"] for a in main_info["automation"] if "Tempo" in a["target"]),
        "scenes": [v(s, "Name", "") for s in ls.findall("Scenes/Scene")],
        "locators": [(fnum(v(l, "Time")), v(l, "Name")) for l in ls.findall("Locators/Locators/Locator")],
        "groove_pool": len(ls.findall("GroovePool/Grooves/Groove")),
        "tracks": tracks,
        "main": main_info,
        "automation_targets": len(targets),
    }



# ---------------------------------------------------------------- .adg / .adv / .alc (D25)
def preset_tree(p: ET.Element) -> dict:
    """GroupDevicePreset / AbletonDevicePreset / Vst3Preset / AuPreset -> nested summary."""
    if p.tag == "GroupDevicePreset":
        rack = p.find("Device")[0]
        macros = int(fnum(v(rack, "NumVisibleMacroControls"), 0))
        names = [v(rack, f"MacroDisplayNames.{i}") for i in range(macros)]
        chains = []
        for b in p.findall("BranchPresets/*") + p.findall("ReturnBranchPresets/*"):
            chains.append({"name": v(b, "Name", ""), "kind": b.tag,
                           "devices": [preset_tree(d) for d in b.findall("DevicePresets/*")]})
        return {"type": rack.tag, "name": v(rack, "UserName") or rack.tag, "macros": names, "chains": chains}
    if p.tag == "AbletonDevicePreset":
        dev = p.find("Device")[0]
        return {"type": dev.tag, "name": v(dev, "UserName") or dev.tag}
    if p.tag in ("Vst3Preset", "AuPreset", "VstPreset"):
        fmt = {"Vst3Preset": "VST3", "AuPreset": "AU", "VstPreset": "VST2"}[p.tag]
        return {"type": p.tag, "name": f'{v(p, "Name") or "?"} [{fmt}]'}
    return {"type": p.tag, "name": p.tag}


def print_preset(t: dict, ind="  "):
    mac = f'  macros={t["macros"]}' if t.get("macros") else ""
    print(f'{ind}- {t["name"]} <{t["type"]}>{mac}')
    for ch in t.get("chains", []):
        print(f'{ind}    chain "{ch["name"]}" ({ch["kind"]})')
        for d in ch["devices"]:
            print_preset(d, ind + "      ")


def dump_preset(path: str, as_json: bool):
    root = load(path)
    body = root[0]
    if body.tag == "LiveSet":  # .alc clip files are a LiveSet with one track/clip
        return None
    tree = preset_tree(body if body.tag != "DevicePreset" else body)
    if as_json:
        json.dump({"file": os.path.basename(path), "creator": root.get("Creator"), "preset": tree}, sys.stdout, indent=1)
        print()
    else:
        print(f'{os.path.basename(path)}  ·  {root.get("Creator")}  ·  schema {root.get("MajorVersion")}/{root.get("MinorVersion")}')
        print_preset(tree)
    return True

# ---------------------------------------------------------------- output
def fmt_dev(d, ind):
    s = f'{ind}- {d["name"]}{"" if d["on"] else " (off)"}'
    if d["type"] not in PLUGIN_TAGS and d["name"] != d["type"]:
        s += f' <{d["type"]}>'
    lines = [s]
    for ch in d.get("chains", []):
        lines.append(f'{ind}    chain "{ch["name"]}"')
        for x in ch["devices"]:
            lines += fmt_dev(x, ind + "      ")
    return lines


def print_text(s: dict):
    print(f'{s["file"]}  ·  {s["creator"]}  ·  schema {s["schema"]}')
    print(f'tempo {s["tempo"]:g} bpm{" (automated)" if s["tempo_automated"] else ""}  ·  '
          f'{len(s["tracks"])} tracks  ·  {len(s["scenes"])} scenes  ·  {len(s["locators"])} locators  ·  '
          f'{s["automation_targets"]} automatable params')
    for t in s["tracks"]:
        grp = f'  in "{t["group_name"]}"' if t["group_name"] else ""
        print(f'\n[{t["type"]}] {t["name"]}{grp}  vol {t["volume_db"]} dB  pan {t["pan"]:+.2f}'
              f'{"  FROZEN" if t["frozen"] else ""}{"" if t["on"] else "  (track off)"}')
        if t["devices"]:
            print("  devices:")
            for d in t["devices"]:
                print("\n".join(fmt_dev(d, "    ")))
        for c in t["clips"]:
            extra = ""
            if c["kind"] == "AudioClip":
                extra = (f'  file={c["file"]!r} {c["sample_rate"]}Hz warp={"on" if c["warped"] else "off"}'
                         f' mode={c["warp_mode"]} markers={len(c["warp_markers"])}')
            else:
                extra = f'  notes={c["note_count"]}'
            print(f'  clip {c["where"]:<12} @{c["time"]:>8.3f} len {c["end"] - c["start"]:>7.3f}  '
                  f'{c["name"]!r}{" loop" if c["loop"] else ""}{extra}')
        for a in t["automation"]:
            if a["points"]:
                print(f'  automation {a["target"]}: {a["points"]} pts {a["span"]} {a["kinds"]}')
    print("\n[Main]")
    for d in s["main"]["devices"]:
        print("\n".join(fmt_dev(d, "    ")))


def scan(dirs):
    ok = fail = 0
    tot = {"tracks": 0, "clips": 0, "devices": 0, "auto": 0}
    t0 = time.perf_counter()
    for base in dirs:
        for dp, _, fs in os.walk(base):
            for f in fs:
                if not f.endswith(".als") or "/Backup" in dp:
                    continue
                p = os.path.join(dp, f)
                try:
                    s = parse(p)
                    ok += 1
                    tot["tracks"] += len(s["tracks"])
                    tot["clips"] += sum(len(t["clips"]) for t in s["tracks"])
                    tot["devices"] += sum(len(t["devices"]) for t in s["tracks"])
                    tot["auto"] += sum(1 for t in s["tracks"] for a in t["automation"] if a["points"])
                except Exception as e:  # noqa: BLE001 - this is a robustness sweep
                    fail += 1
                    print(f"FAIL {p}: {type(e).__name__}: {e}", file=sys.stderr)
    dt = time.perf_counter() - t0
    print(f"parsed {ok} sets, {fail} failed, {dt:.1f}s; totals {tot}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("paths", nargs="+")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--notes", action="store_true", help="include every MIDI note")
    ap.add_argument("--scan", action="store_true", help="treat paths as directories and sweep them")
    a = ap.parse_args()
    if a.scan:
        return scan(a.paths)
    for p in a.paths:
        if p.endswith((".adg", ".adv")) and dump_preset(p, a.json):
            continue
        s = parse(p, a.notes)
        if a.json:
            json.dump(s, sys.stdout, indent=1, default=str)
            print()
        else:
            print_text(s)


if __name__ == "__main__":
    main()
