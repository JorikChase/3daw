#!/usr/bin/env python3
"""Build the `.als` writer's XML templates (src/io/als_tmpl/*.xml) from sets Live itself wrote.

Clean-room (D2, D25): reads only the gzipped XML of Live sets (Jorik's own, read-only). Each
template is one element as Live 12.2.7 serialises it, stripped of content (clips, devices,
envelopes, plug-in parameters, preset/browser references, personal paths) with placeholders:

    {{KEY}}      a value the writer fills in (escaped)
    {{*KEY}}     a block of child elements the writer inserts (indented to the marker's column)
    {{@N}}       a pointee-space id: N + the instance's id offset (AutomationTarget/*Target/Pointee
                 ids and the PointeeId values that refer to them), so every inserted copy gets
                 fresh, unique ids and `NextPointeeId` can be raised above all of them

Usage:
    python3 -I scripts/als_templates.py SETS.txt
SETS.txt lists .als paths (one per line). The skeleton, audio track, return tracks and take lane
come from the repo's fixture (experiments/R10-formats/fixtures/taigidechted.als); every other
element is the smallest instance found in a Live 12.2.7 set of the list.
"""
import copy
import gzip
import os
import re
import sys
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "src", "io", "als_tmpl")
FIXTURE = os.path.join(ROOT, "experiments", "R10-formats", "fixtures", "taigidechted.als")
LIVE = 'Creator="Ableton Live 12.2.7"'
SCENES = 8
MIDI_CLIP = "LiveSet/Tracks/MidiTrack/DeviceChain/MainSequencer/ClipTimeable/ArrangerAutomation/Events/MidiClip"
DEVICES = (("eq8", "Eq8"), ("compressor", "Compressor2"), ("delay", "Delay"), ("reverb", "Reverb"),
           ("saturator", "Saturator"), ("limiter", "Limiter"), ("multiband", "MultibandDynamics"),
           ("utility", "StereoGain"))  # the skeleton's scene count; every track template gets this many clip slots


def load(path):
    return ET.fromstring(gzip.open(path).read())


def clear(el):
    for c in list(el):
        el.remove(c)
    el.text = None


def mark(el, key):
    """Replace el's children with a block marker {{*key}}."""
    clear(el)
    m = ET.SubElement(el, "__BLOCK__", K=key)
    return m


def setv(el, path, val):
    e = el.find(path) if path else el
    if e is None:
        raise KeyError(path)
    e.set("Value", val)


def is_pointee(tag):
    """Elements whose Id lives in the set-wide pointee space (NextPointeeId): automation and
    modulation targets, MIDI controller targets, device pointees."""
    return tag.endswith("Target") or tag == "Pointee" or re.fullmatch(r"ControllerTargets\.\d+", tag) is not None


def ids_to_offsets(el):
    for e in el.iter():
        if e.get("Id") is not None and is_pointee(e.tag):
            e.set("Id", "{{@%s}}" % e.get("Id"))
        if e.tag == "PointeeId" and e.get("Value") not in (None, "", "-1"):
            e.set("Value", "{{@%s}}" % e.get("Value"))


def neutral(el):
    """Drop references to presets, browser items and files Live used for this element."""
    for e in el.iter():
        if e.tag == "LastPresetRef":
            clear(e)
            ET.SubElement(e, "Value")
        elif e.tag == "SourceContext":
            # a device's holds a <Value> wrapper; a sample's (SampleRef) is a bare list, and
            # Live 12.2 refuses a set with a <Value> there ("Unknown class 'Value'")
            had = e.find("Value") is not None
            clear(e)
            if had:
                ET.SubElement(e, "Value")
        elif e.tag == "PresetRef":
            clear(e)
        elif e.tag in ("UserName", "Annotation") and e.get("Value") is not None:
            e.set("Value", "")
        elif e.tag in ("WinPosX", "WinPosY"):
            e.set("Value", "0")
    for e in el.iter():
        for k in ("LomId", "LomIdView"):
            pass
    for env in el.iter("AutomationEnvelopes"):
        envs = env.find("Envelopes")
        if envs is not None:
            clear(envs)


def slots(seq, n=SCENES):
    """Normalise a ClipSlotList (or GroupTrackSlot list) to n empty slots."""
    if seq is None or len(seq) == 0:
        return  # return tracks have no clip slots
    proto = copy.deepcopy(seq[0])
    for v in proto.iter("Value"):
        clear(v)
    clear(seq)
    for i in range(n):
        s = copy.deepcopy(proto)
        s.set("Id", str(i))
        seq.append(s)


def strip_track(tr):
    tr.set("Id", "{{ID}}")
    setv(tr, "Name/EffectiveName", "{{NAME}}")
    setv(tr, "Name/UserName", "{{NAME}}")
    if tr.find("Name/MemorizedFirstClipName") is not None:
        setv(tr, "Name/MemorizedFirstClipName", "")
    setv(tr, "Color", "{{COLOR}}")
    setv(tr, "TrackGroupId", "{{GROUP_ID}}")
    if tr.find("TrackUnfolded") is not None:
        setv(tr, "TrackUnfolded", "true")
    # plug-in automation envelopes (als_write: the track's devices' parameters and on/off)
    mark(tr.find("AutomationEnvelopes/Envelopes"), "ENVELOPES")
    if tr.find("Freeze") is not None:
        setv(tr, "Freeze", "{{FREEZE=false}}")
    if tr.find("NeedArrangerRefreeze") is not None:
        setv(tr, "NeedArrangerRefreeze", "{{REFREEZE=true}}")
    for k in ("SavedPlayingSlot",):
        if tr.find(k) is not None:
            setv(tr, k, "-1")
    if tr.find("SavedPlayingOffset") is not None:
        setv(tr, "SavedPlayingOffset", "0")
    if tr.find("IsContentSelectedInDocument") is not None:
        setv(tr, "IsContentSelectedInDocument", "false")
    dc = tr.find("DeviceChain")
    lanes = dc.find("AutomationLanes/AutomationLanes")
    if lanes is not None:
        for ln in list(lanes)[1:]:
            lanes.remove(ln)
        for ln in lanes:
            for k in ("SelectedDevice", "SelectedEnvelope"):
                if ln.find(k) is not None:
                    setv(ln, k, "0")
    out = dc.find("AudioOutputRouting")
    if out is not None:
        setv(out, "Target", "{{OUT_TARGET}}")
        setv(out, "UpperDisplayString", "{{OUT_UPPER}}")
        setv(out, "LowerDisplayString", "")
    mx = dc.find("Mixer")
    mark(mx.find("Sends"), "SENDS")
    setv(mx, "Volume/Manual", "{{VOLUME}}")
    setv(mx, "Pan/Manual", "{{PAN}}")
    setv(mx, "Speaker/Manual", "{{SPEAKER}}")
    setv(mx, "SoloSink", "{{SOLO}}")
    mark(dc.find("DeviceChain/Devices"), "DEVICES")
    for seqname in ("MainSequencer", "FreezeSequencer"):
        seq = dc.find(seqname)
        if seq is None:
            continue
        slots(seq.find("ClipSlotList"))
        for ev in seq.iter("Events"):
            clear(ev)
        rec = seq.find("Recorder/IsArmed")
        if rec is not None:
            rec.set("Value", "false")
        tc = seq.find("Recorder/TakeCounter")
        if tc is not None and seqname == "MainSequencer":
            tc.set("Value", "{{TAKE_COUNTER}}")
    ms = dc.find("MainSequencer")
    if ms is not None:
        ev = ms.find("Sample/ArrangerAutomation/Events")
        if ev is None:
            ev = ms.find("ClipTimeable/ArrangerAutomation/Events")
        mark(ev, "CLIPS")
    fs = dc.find("FreezeSequencer")
    if fs is not None:  # a frozen track's audio (als_write: the track's frozen media)
        mark(fs.find("Sample/ArrangerAutomation/Events"), "FREEZE_CLIPS")
    tl = tr.find("TakeLanes/TakeLanes")
    if tl is not None:
        mark(tl, "TAKE_LANES")
        setv(tr, "TakeLanes/AreTakeLanesFolded", "{{LANES_FOLDED}}")
    if tr.find("Slots") is not None:  # group tracks: one GroupTrackSlot per scene
        slots(tr.find("Slots"))
    ids_to_offsets(tr)
    neutral(tr)
    # neutral() blanked Name/UserName; put the placeholder back
    setv(tr, "Name/UserName", "{{NAME}}")


def strip_clip(c, midi):
    c.set("Id", "{{ID}}")
    c.set("Time", "{{TIME}}")
    setv(c, "CurrentStart", "{{START}}")
    setv(c, "CurrentEnd", "{{END}}")
    for k, v in (("LoopStart", "LOOP_START"), ("LoopEnd", "LOOP_END"), ("StartRelative", "START_REL"),
                 ("LoopOn", "LOOP_ON"), ("OutMarker", "OUT_MARKER"), ("HiddenLoopStart", "LOOP_START"),
                 ("HiddenLoopEnd", "LOOP_END")):
        setv(c, "Loop/" + k, "{{%s}}" % v)
    setv(c, "Name", "{{NAME}}")
    setv(c, "Color", "{{COLOR}}")
    clear(c.find("Envelopes/Envelopes"))
    setv(c, "ScrollerTimePreserver/LeftTime", "{{LOOP_START}}")
    setv(c, "ScrollerTimePreserver/RightTime", "{{LOOP_END}}")
    setv(c, "TimeSelection/AnchorTime", "0")
    setv(c, "TimeSelection/OtherTime", "0")
    setv(c, "GrooveSettings/GrooveId", "-1")
    setv(c, "TakeId", "{{TAKE_ID}}")
    ts = c.findall("TimeSignature/TimeSignatures/RemoteableTimeSignature")
    for t in ts[1:]:
        c.find("TimeSignature/TimeSignatures").remove(t)
    setv(ts[0], "Numerator", "{{TS_NUM}}")
    setv(ts[0], "Denominator", "{{TS_DEN}}")
    setv(ts[0], "Time", "0")
    setv(c, "Disabled", "{{DISABLED}}")
    setv(c, "IsWarped", "{{WARPED}}")
    if midi:
        mark(c.find("Notes/KeyTracks"), "KEY_TRACKS")
        clear(c.find("Notes/PerNoteEventStore/EventLists"))
        clear(c.find("Notes/NoteProbabilityGroups"))
        setv(c, "Notes/ProbabilityGroupIdGenerator/NextId", "1")
        setv(c, "Notes/NoteIdGenerator/NextId", "{{NEXT_NOTE_ID}}")
    else:
        fr = c.find("SampleRef/FileRef")
        setv(fr, "RelativePathType", "{{REL_TYPE}}")
        setv(fr, "RelativePath", "{{REL_PATH}}")
        setv(fr, "Path", "{{ABS_PATH}}")
        setv(fr, "LivePackName", "")
        setv(fr, "LivePackId", "")
        setv(fr, "OriginalFileSize", "{{FILE_SIZE}}")
        setv(fr, "OriginalCrc", "0")
        sr = c.find("SampleRef")
        setv(sr, "LastModDate", "{{MOD_DATE}}")
        setv(sr, "DefaultDuration", "{{FRAMES}}")
        setv(sr, "DefaultSampleRate", "{{RATE}}")
        if sr.find("SamplesToAutoWarp") is not None:
            setv(sr, "SamplesToAutoWarp", "0")
        clear(c.find("Onsets/UserOnsets"))
        setv(c, "Onsets/HasUserOnsets", "false")
        setv(c, "WarpMode", "{{WARP_MODE}}")
        setv(c, "TransientResolution", "{{TRANSIENT_RES}}")
        setv(c, "TransientLoopMode", "{{TRANSIENT_LOOP}}")
        setv(c, "TransientEnvelope", "{{TRANSIENT_ENV}}")
        setv(c, "Fades/FadeInLength", "{{FADE_IN}}")
        setv(c, "Fades/FadeOutLength", "{{FADE_OUT}}")
        setv(c, "PitchCoarse", "{{PITCH_COARSE}}")
        setv(c, "PitchFine", "{{PITCH_FINE}}")
        setv(c, "SampleVolume", "{{GAIN}}")
        mark(c.find("WarpMarkers"), "WARP_MARKERS")
        clear(c.find("SavedWarpMarkersForStretched"))
        setv(c, "MarkersGenerated", "false")
        if c.find("IsSongTempoLeader") is not None:
            setv(c, "IsSongTempoLeader", "false")
    ids_to_offsets(c)
    neutral(c)


def param_slots(d, path=()):
    """Every parameter below a built-in device (an element with a Manual child) gets a
    placeholder with its template value as the default: {{P.Path.To.Param=value}}."""
    for c in d:
        m = c.find("Manual")
        if m is not None and m.get("Value") is not None and not m.get("Value").startswith("{{"):
            key = ".".join(path + (c.tag,))
            m.set("Value", "{{P.%s=%s}}" % (key, m.get("Value")))
        elif len(c) and c.tag not in ("ParameterList", "PluginDesc", "SourceContext", "LastPresetRef"):
            param_slots(c, path + (c.tag,))


def strip_device(d, plugin=None):
    d.set("Id", "{{ID}}")
    setv(d, "On/Manual", "{{ON}}")
    if not plugin:
        param_slots(d)
    ids_to_offsets(d)
    neutral(d)
    setv(d, "UserName", "{{USER_NAME}}")
    if plugin:
        pl = d.find("ParameterList")
        if pl is not None:  # als_write: one entry per automated parameter
            mark(pl, "PARAMETER_LIST")
        info = d.find("PluginDesc")[0]
        setv(info, "NumAudioInputs", "{{AUDIO_INS}}")
        setv(info, "NumAudioOutputs", "1")
        setv(info, "IsPlaceholderDevice", "false")
        if plugin == "vst3":
            pre = info.find("Preset/Vst3Preset")
            pre.set("Id", "0")
            for f in range(4):
                setv(pre, "Uid/Fields.%d" % f, "{{UID%d}}" % f)
                setv(info, "Uid/Fields.%d" % f, "{{UID%d}}" % f)
            setv(pre, "DeviceType", "{{DEVICE_TYPE}}")
            setv(info, "DeviceType", "{{DEVICE_TYPE}}")
            mark(pre.find("ProcessorState"), "PROCESSOR_STATE")
            mark(pre.find("ControllerState"), "CONTROLLER_STATE")
            setv(pre, "Name", "")
            setv(info, "Name", "{{PLUGIN_NAME}}")
        else:
            pre = info.find("Preset/AuPreset")
            pre.set("Id", "0")
            setv(info, "ComponentType", "{{AU_TYPE}}")
            setv(info, "ComponentSubType", "{{AU_SUBTYPE}}")
            setv(info, "ComponentManufacturer", "{{AU_MANUFACTURER}}")
            setv(info, "ComponentFlags", "0")
            setv(info, "Name", "{{PLUGIN_NAME}}")
            setv(info, "Manufacturer", "{{AU_MANUFACTURER_NAME}}")
            mark(pre.find("Buffer"), "BUFFER")
            setv(pre, "Name", "")
            setv(pre, "Manufacturer", "{{AU_MANUFACTURER}}")
            setv(pre, "SubType", "{{AU_SUBTYPE}}")
            setv(pre, "Type", "{{AU_TYPE}}")
            if info.find("IsUnusable") is not None:
                setv(info, "IsUnusable", "false")
    # SideChain inputs etc. must not point at another track of the source set
    for e in d.iter("Target"):
        v = e.get("Value") or ""
        if v.startswith("AudioIn/Track") or v.startswith("MidiIn/Track"):
            raise SystemExit("device template routes to a track: " + v)


def serialise(el, indent):
    ET.indent(el, space="\t", level=0)
    s = ET.tostring(el, encoding="unicode", short_empty_elements=True)
    s = re.sub(r'<__BLOCK__ K="([A-Z_0-9]+)" />', r"{{*\1}}", s)
    # Live writes "<Tag />" (space before the slash), as ElementTree does; keep tabs only
    return s.rstrip() + "\n"


def write(name, el):
    s = serialise(el, 0)
    for bad in ("/Users/", "/Volumes/", "Library/Audio", "Ableton/User Library"):
        if bad in s:
            raise SystemExit(f"{name}: personal path left ({bad})")
    with open(os.path.join(OUT, name + ".xml"), "w") as f:
        f.write(s)
    print(f"{name}.xml  {len(s.splitlines())} lines")


QUERIES = {}


def smallest(sets, xpath, cond=None):
    """The smallest element matching xpath (and cond) in any Live 12.2.7 set of the list.
    All queries are answered in one pass over the sets (see `prefetch`)."""
    best = QUERIES[(xpath, cond is not None)]
    if best is None:
        raise SystemExit("not found: " + xpath)
    print(f"  {xpath}: {best[2]}", file=sys.stderr)
    return copy.deepcopy(best[1])


def prefetch(sets, queries):
    for q in queries:
        QUERIES[(q[0], q[1] is not None)] = None
    for p in sets:
        try:
            raw = gzip.open(p).read()
        except Exception:
            continue
        if LIVE.encode() not in raw[:400]:
            continue
        r = ET.fromstring(raw)
        for xpath, cond in queries:
            if xpath.split("/")[-1].encode() not in raw:
                continue
            key = (xpath, cond is not None)
            for e in r.findall(xpath):
                if cond and not cond(e):
                    continue
                n = len(ET.tostring(e))
                if QUERIES[key] is None or n < QUERIES[key][0]:
                    QUERIES[key] = (n, copy.deepcopy(e), p)


def skeleton(root):
    ls = root.find("LiveSet")
    setv(ls, "NextPointeeId", "{{NEXT_POINTEE_ID}}")
    setv(ls, "OverwriteProtectionNumber", ls.find("OverwriteProtectionNumber").get("Value"))
    mark(ls.find("Tracks"), "TRACKS")
    mark(ls.find("SendsPre"), "SENDS_PRE")
    main = ls.find("MainTrack")
    mx = main.find("DeviceChain/Mixer")
    tempo_id = mx.find("Tempo/AutomationTarget").get("Id")
    ts_id = mx.find("TimeSignature/AutomationTarget").get("Id")
    setv(mx, "Tempo/Manual", "{{TEMPO}}")
    setv(mx, "TimeSignature/Manual", "{{TIME_SIG}}")
    setv(mx, "Volume/Manual", "{{MAIN_VOLUME}}")
    setv(mx, "Pan/Manual", "{{MAIN_PAN}}")
    mark(main.find("DeviceChain/DeviceChain/Devices"), "MAIN_DEVICES")
    # the main track's default envelopes hold the tempo and meter too (event at -63072000)
    for env in main.findall("AutomationEnvelopes/Envelopes/AutomationEnvelope"):
        pid = env.find("EnvelopeTarget/PointeeId").get("Value")
        evs = env.find("Automation/Events")
        keep = [e for e in evs if float(e.get("Time")) < -60000000]
        clear(evs)
        for e in keep:
            if pid == tempo_id:
                e.set("Value", "{{TEMPO}}")
            elif pid == ts_id:
                e.set("Value", "{{TIME_SIG}}")
            evs.append(e)
    # plug-in automation on Main's devices (als_write) after the kept tempo/meter envelopes
    ET.SubElement(main.find("AutomationEnvelopes/Envelopes"), "__BLOCK__", K="MAIN_ENVELOPES")
    clear(main.find("DeviceChain/Mixer/Sends")) if main.find("DeviceChain/Mixer/Sends") is not None else None
    # Main's sends list stays empty (Live keeps none on Main)
    for k in ("Locators/Locators", "GroovePool/Grooves", "DetailClipKeyMidis", "ContentLanes", "ExpressionLanes"):
        e = ls.find(k)
        if e is not None:
            clear(e)
    for sc in ls.findall("Scenes/Scene"):
        setv(sc, "Name", "")
        setv(sc, "Annotation", "")
    tp = ls.find("Transport")
    setv(tp, "LoopOn", "false")
    setv(tp, "CurrentTime", "0")
    if ls.find("HighlightedTrackIndex") is not None:
        setv(ls, "HighlightedTrackIndex", "0")
    ph = ls.find("PreHearTrack")
    clear(ph.find("DeviceChain/DeviceChain/Devices"))
    ids_to_offsets(root)  # offset 0 for the set itself
    neutral(ls.find("MainTrack"))
    neutral(ls.find("PreHearTrack"))
    root.set("Creator", "{{CREATOR}}")
    if "Revision" in root.attrib:
        del root.attrib["Revision"]


def main():
    sets = [l.strip() for l in open(sys.argv[1]) if l.strip()]
    os.makedirs(OUT, exist_ok=True)
    has_keys = lambda e: e.find("Notes/KeyTracks/KeyTrack") is not None
    is_vst3 = lambda e: e.find("PluginDesc/Vst3PluginInfo") is not None
    is_au = lambda e: e.find("PluginDesc/AuPluginInfo") is not None
    queries = [("LiveSet/Tracks/MidiTrack", None), ("LiveSet/Tracks/GroupTrack", None),
               (MIDI_CLIP, has_keys), (".//DeviceChain/DeviceChain/Devices/PluginDevice", is_vst3),
               (".//DeviceChain/DeviceChain/Devices/AuPluginDevice", is_au)]
    queries += [(".//DeviceChain/DeviceChain/Devices/" + t, None) for _, t in DEVICES]
    prefetch(sets, queries)
    fx = load(FIXTURE)
    ls = fx.find("LiveSet")

    # skeleton (from a copy: the track/clip templates below come from the original tree)
    sk = copy.deepcopy(fx)
    skeleton(sk)
    s = '<?xml version="1.0" encoding="UTF-8"?>\n' + serialise(sk, 0)
    with open(os.path.join(OUT, "set.xml"), "w") as f:
        f.write(s)
    print(f"set.xml  {len(s.splitlines())} lines")

    # audio track: the fixture's track with a take lane and an arrangement clip
    at = copy.deepcopy(ls.find("Tracks/AudioTrack"))
    clip = copy.deepcopy(at.find("DeviceChain/MainSequencer/Sample/ArrangerAutomation/Events/AudioClip"))
    lane = copy.deepcopy(at.find("TakeLanes/TakeLanes/TakeLane"))
    strip_track(at)
    write("audio_track", at)
    strip_clip(clip, midi=False)
    write("audio_clip", clip)
    # take lane: Id, Name, clips
    lane.set("Id", "{{ID}}")
    setv(lane, "Name", "{{NAME}}")
    mark(lane.find("ClipAutomation/Events"), "CLIPS")
    if lane.find("IsContentSelectedInDocument") is not None:
        setv(lane, "IsContentSelectedInDocument", "false")
    ids_to_offsets(lane)
    neutral(lane)
    write("take_lane", lane)

    rt = copy.deepcopy(ls.find("Tracks/ReturnTrack"))
    strip_track(rt)
    write("return_track", rt)
    # one send slot (TrackSendHolder) and SendPreBool, from the fixture
    holder = copy.deepcopy(ls.find("Tracks/AudioTrack/DeviceChain/Mixer/Sends/TrackSendHolder"))
    holder.set("Id", "{{ID}}")
    setv(holder, "Send/Manual", "{{AMOUNT}}")
    setv(holder, "EnabledByUser", "{{ENABLED}}")
    ids_to_offsets(holder)
    write("send", holder)

    mt = smallest(sets, "LiveSet/Tracks/MidiTrack")
    strip_track(mt)
    write("midi_track", mt)
    gt = smallest(sets, "LiveSet/Tracks/GroupTrack")
    strip_track(gt)
    write("group_track", gt)
    mc = smallest(sets, MIDI_CLIP, has_keys)
    strip_clip(mc, midi=True)
    write("midi_clip", mc)

    for name, tag in DEVICES:
        d = smallest(sets, ".//DeviceChain/DeviceChain/Devices/" + tag)
        strip_device(d)
        write("dev_" + name, d)
    v3 = smallest(sets, ".//DeviceChain/DeviceChain/Devices/PluginDevice", is_vst3)
    strip_device(v3, "vst3")
    write("dev_vst3", v3)
    au = smallest(sets, ".//DeviceChain/DeviceChain/Devices/AuPluginDevice", is_au)
    strip_device(au, "au")
    write("dev_au", au)


if __name__ == "__main__":
    main()
