"""R18 feature sweep over Live sets: counts DOM features per set (read-only, clean-room: only the XML Live saved, D2/D25).

Usage:  python3 -I als_features.py LIST_OF_ALS_PATHS.txt OUT.json
        python3 -I als_features.py --summary OUT.json > summary.json   (aggregate only, no set names)
"""
import gzip, sys, json, collections, xml.etree.ElementTree as ET
RACKS = {"AudioEffectGroupDevice","InstrumentGroupDevice","MidiEffectGroupDevice","DrumGroupDevice"}
PLUG = {"PluginDevice","AuPluginDevice"}
MX = {"MxDeviceAudioEffect","MxDeviceMidiEffect","MxDeviceInstrument"}
def V(e, path, d=None):
    x = e.find(path)
    return x.get("Value") if x is not None else d
def F(e, path, d=0.0):
    v = V(e, path); 
    try: return float(v)
    except: return d
def T(e, path): return V(e, path) == "true"

def scan(path):
    root = ET.parse(gzip.open(path)).getroot()
    ls = root.find("LiveSet")
    f = collections.Counter()   # feature -> instance count
    dev_tags = collections.Counter()
    f["creator:" + root.get("Creator","?")] += 1
    # ---------- target map: AutomationTarget / ModulationTarget id -> class
    tmap = {}; modids = set()
    def walk(e, stack):
        stack.append(e.tag)
        for c in e:
            if c.tag in ("AutomationTarget","ModulationTarget") or c.tag.endswith("ModulationTarget"):
                cid = c.get("Id")
                if cid is None: continue
                if c.tag != "AutomationTarget": modids.add(cid)
                tmap[cid] = classify(list(stack[:-1]), e)
            walk(c, stack)
        stack.pop()
    def classify(stack, param):
        s = stack; tag = param.tag
        # nearest device = element right under a "Devices" list
        dev = None; depth_racks = 0
        for i in range(len(s)-1):
            if s[i] == "Devices": dev = s[i+1]
        if "MainTrack" in s and s[-1] == "Mixer":
            if tag in ("Tempo","TimeSignature","GlobalGrooveAmount","CrossFade"): return "song:" + tag
        if dev is None:
            if s[-1] == "Mixer": return "mixer:" + ("Send" if tag=="Send" else tag)
            if "MainSequencer" in s: return "clip:sequencer"
            return "other:" + tag
        if s[-1] == "MixerDevice" or (len(s)>1 and s[-2]=="MixerDevice"): return "chainmixer"
        if tag.startswith("MacroControls"): return "macro"
        if dev in PLUG: return "plugin"
        if dev in MX: return "m4l"
        return "builtin:" + dev
    walk(ls, [])
    # ---------- tracks
    tracks = list(ls.find("Tracks")) + [ls.find("MainTrack")] if ls.find("MainTrack") is not None else list(ls.find("Tracks"))
    groups = {}
    for t in ls.find("Tracks"):
        f["track:" + t.tag] += 1
        gid = V(t, "TrackGroupId", "-1")
        groups[t.get("Id")] = gid
        if T(t, "Freeze"): f["track.frozen"] += 1
        if F(t, "TrackDelay/Value") != 0: f["track.delay"] += 1
        if V(t, "LinkedTrackGroupId", "-1") != "-1": f["track.linked"] += 1
        if V(t, "Name/Annotation"): f["track.annotation"] += 1
        if V(t, "Name/UserName"): f["track.username"] += 1
        m = t.find("DeviceChain/Mixer")
        if m is not None:
            if V(m, "PanMode") == "1": f["mixer.split_pan"] += 1
            if F(m, "Pan/Manual") != 0: f["mixer.pan"] += 1
            if F(m, "Volume/Manual", 1) != 1: f["mixer.volume"] += 1
            if V(m, "Speaker/Manual") == "false": f["mixer.mute"] += 1
            if T(m, "SoloSink"): f["mixer.solo"] += 1
            if V(m, "CrossFadeState/Manual", "1") != "1": f["mixer.xfade_assign"] += 1
            for s in m.iter("Send"):
                if F(s, "Manual", 0) > 0.0003163: f["mixer.send_active"] += 1
        seq = t.find("DeviceChain/MainSequencer")
        if seq is not None:
            if V(seq, "MonitoringEnum", "1") != "1": f["track.monitoring_nondefault"] += 1
            if V(seq, "Recorder/IsArmed") == "true": f["track.armed"] += 1
        for r in ("AudioInputRouting","MidiInputRouting","AudioOutputRouting","MidiOutputRouting"):
            tg = V(t, f"DeviceChain/{r}/Target", "")
            dflt = {"AudioOutputRouting": ("AudioOut/Main","AudioOut/Master","AudioOut/GroupTrack"),
                    "MidiOutputRouting": ("MidiOut/None",),
                    "AudioInputRouting": ("AudioIn/External/S0","AudioIn/External/M0","AudioIn/None","AudioIn/External/S1","AudioIn/External/M1"),
                    "MidiInputRouting": ("MidiIn/External.All/-1","MidiIn/None",)}[r]
            if tg and not tg.startswith(dflt) and not any(tg.startswith(x) for x in dflt):
                kind = "track" if "/Track." in tg or "TrackIn" in tg or "Track." in tg else tg.split("/")[0] + "/" + (tg.split("/")[1] if "/" in tg else "")
                f[f"routing.{r}.custom"] += 1
                if "Track." in tg: f["routing.track_to_track"] += 1
        # take lanes
        for tl in t.iterfind("TakeLanes/TakeLanes/TakeLane"):
            f["take.lane"] += 1
            for c in tl.iterfind("ClipAutomation/Events/*"): f["take.clip"] += 1
    # group nesting depth
    def depth(i):
        d = 0
        while groups.get(i, "-1") != "-1" and d < 20: i = groups[i]; d += 1
        return d
    for i in groups:
        if depth(i) >= 2: f["track.nested_group(depth>=2)"] += 1
    # ---------- clips
    def clip(c, where):
        f[f"clip.{where}.{c.tag}"] += 1
        if T(c, "Disabled"): f["clip.disabled"] += 1
        if V(c, "Annotation"): f["clip.annotation"] += 1
        if V(c, "LaunchMode", "0") != "0": f["clip.launch_mode"] += 1
        if V(c, "LaunchQuantisation", "0") != "0": f["clip.launch_quant"] += 1
        if T(c, "Legato"): f["clip.legato"] += 1
        if T(c, "FollowAction/FollowActionEnabled"): f["clip.follow_action"] += 1
        if V(c, "GrooveSettings/GrooveId", "-1") != "-1": f["clip.groove"] += 1
        if T(c, "IsInKey"): f["clip.in_key(scale)"] += 1
        if F(c, "VelocityAmount") != 0: f["clip.velocity_amount"] += 1
        ts = c.findall("TimeSignature/TimeSignatures/RemoteableTimeSignature")
        if any(V(x,"Numerator")!="4" or V(x,"Denominator")!="4" for x in ts): f["clip.timesig_not_4_4"] += 1
        lo = c.find("Loop")
        if lo is not None and T(lo, "LoopOn") and where == "arr":
            ln = F(c,"CurrentEnd")-F(c,"CurrentStart"); ll = F(lo,"LoopEnd")-F(lo,"LoopStart")
            if ll > 0 and ln > ll + 1e-6: f["clip.arr_looped_repeats"] += 1
        envs = c.findall("Envelopes/Envelopes/ClipEnvelope")
        for e in envs:
            pid = V(e, "EnvelopeTarget/PointeeId")
            cls = tmap.get(pid, "unresolved")
            kind = "modulation" if pid in modids else "automation"
            f[f"clip.envelope.{kind}"] += 1
            f[f"clip.envelope_target.{cls.split(':')[0]}"] += 1
            if V(e, "LoopSlot/Value") is not None and len(e.find("LoopSlot/Value") or []) : f["clip.envelope.unlinked_loop"] += 1
        if c.tag == "AudioClip":
            if T(c, "IsWarped"): f["audio.warped"] += 1; f[f"audio.warpmode.{V(c,'WarpMode')}"] += 1
            wm = c.findall("WarpMarkers/WarpMarker")
            if len(wm) > 2: f["audio.warp_markers>2"] += 1
            if V(c, "Fades/IsDefaultFadeIn") == "false" or V(c, "Fades/IsDefaultFadeOut") == "false": f["audio.fade_custom"] += 1
            if any(F(c, f"Fades/{k}") != 0 for k in ("FadeInCurveSkew","FadeInCurveSlope","FadeOutCurveSkew","FadeOutCurveSlope")): f["audio.fade_curve"] += 1
            if V(c, "Fades/CrossfadeInState", "0") != "0": f["audio.crossfade"] += 1
            if F(c, "PitchCoarse") != 0 or F(c, "PitchFine") != 0: f["audio.pitched"] += 1
            if abs(F(c, "SampleVolume", 1) - 1) > 1e-6: f["audio.gain"] += 1
            if T(c, "Ram"): f["audio.ram"] += 1
            if T(c, "Onsets/HasUserOnsets"): f["audio.user_onsets"] += 1
        else:
            notes = c.findall("Notes/KeyTracks/KeyTrack/Notes/MidiNoteEvent")
            f["midi.notes"] += len(notes)
            for n in notes:
                if n.get("Probability") not in (None, "1"): f["midi.note_probability"] += 1
                if n.get("VelocityDeviation") not in (None, "0"): f["midi.note_vel_deviation"] += 1
                if n.get("IsEnabled") == "false": f["midi.note_disabled"] += 1
                if n.get("OffVelocity") not in (None, "64"): f["midi.note_release_vel"] += 1
                v = float(n.get("Velocity", "100"))
                if v != int(v): f["midi.note_fractional_velocity"] += 1
            pn = c.find("Notes/PerNoteEventStore/EventLists")
            if pn is not None and len(pn): f["midi.mpe_clip"] += 1; f["midi.mpe_lists"] += len(pn)
            if V(c, "BankSelectCoarse", "-1") != "-1" or V(c, "ProgramChange", "-1") != "-1": f["midi.program_change"] += 1
            if V(c, "ScaleInformation/Name", "0") != "0" or V(c, "ScaleInformation/Root", "0") != "0": f["midi.clip_scale_set"] += 1
    for t in ls.find("Tracks"):
        seq = t.find("DeviceChain/MainSequencer")
        if seq is None: continue
        for c in seq.iterfind("Sample/ArrangerAutomation/Events/*"): clip(c, "arr")
        for c in seq.iterfind("ClipTimeable/ArrangerAutomation/Events/*"): clip(c, "arr")
        for c in seq.iterfind("ClipSlotList/ClipSlot/ClipSlot/Value/*"): clip(c, "session")
        for tl in t.iterfind("TakeLanes/TakeLanes/TakeLane/ClipAutomation/Events/*"): clip(tl, "take")
        fz = t.find("DeviceChain/FreezeSequencer")
        if fz is not None:
            for c in fz.iter("AudioClip"): f["freeze.clip"] += 1
    # ---------- automation (track + main)
    for t in list(ls.find("Tracks")) + [ls.find("MainTrack")]:
        if t is None: continue
        for e in t.iterfind("AutomationEnvelopes/Envelopes/AutomationEnvelope"):
            ev = e.findall("Automation/Events/*")
            real = [x for x in ev if x.get("Time") != "-63072000"]
            pid = V(e, "EnvelopeTarget/PointeeId")
            cls = tmap.get(pid, "unresolved")
            if cls in ("song:TimeSignature",):
                vals = {x.get("Value") for x in ev}
                if vals - {"201"} or len(real) > 0: f["song.timesig_changes"] += 1
                continue
            if cls == "song:Tempo":
                vals = {x.get("Value") for x in ev}
                if len(vals) > 1: f["song.tempo_automation"] += 1
                continue
            if not real: f["auto.empty_envelope"] += 1; continue
            f["auto.envelope"] += 1
            f["auto.events"] += len(real)
            f["auto.target." + cls.split(":")[0] + (":" + cls.split(":")[1] if cls.startswith(("mixer","song")) else "")] += 1
            if any(x.get("CurveControl1X") for x in ev): f["auto.curved_segments"] += 1
            if any(x.tag != "FloatEvent" for x in ev): f["auto.bool_or_enum"] += 1
    # locked envelopes
    for x in ls.iter("LockEnvelope"):
        if x.get("Value") not in ("0", None): f["auto.lock_envelope"] += 1
    # ---------- devices (all chains, nested)
    def devices(chain, depth, top):
        for d in chain:
            dev_tags[d.tag] += 1
            f["dev.total"] += 1
            if top: f["dev.top_level"] += 1
            if V(d, "On/Manual") == "false": f["dev.off"] += 1
            if d.tag in RACKS:
                f["rack." + d.tag] += 1
                f["rack.depth_max"] = max(f["rack.depth_max"], depth + 1)
                br = d.findall("Branches/*")
                f["rack.chains"] += len(br)
                nm = int(V(d, "NumVisibleMacroControls", "8") or 8)
                names = [V(d, f"MacroDisplayNames.{i}", "") for i in range(16)]
                if any(n and not n.startswith("Macro ") for n in names): f["rack.named_macros"] += 1
                if d.findall("MacroVariations/MacroSnapshots/*"): f["rack.variations"] += 1
                if d.findall("ReturnBranches/*"): f["rack.drum_returns"] += 1
                for b in br:
                    if T(b, "IsSoloed"): f["rack.chain_solo"] += 1
                    if V(b, "ZoneSettings/KeyRange/Min") is not None:
                        pass
                    if b.find("BranchSelectorRange") is not None and F(b, "BranchSelectorRange/Max", 127) < 127: f["rack.chain_select_zones"] += 1
                    for dc in b.iter("Devices"):
                        devices(list(dc), depth + 1, False); break
            elif d.tag == "AuPluginDevice": f["plugin.au"] += 1
            elif d.tag in PLUG:
                if d.find(".//VstPluginInfo") is not None: f["plugin.vst2"] += 1
                elif d.find(".//Vst3PluginInfo") is not None: f["plugin.vst3"] += 1
                else: f["plugin.other"] += 1
                f["plugin.params_configured"] += len(d.findall("ParameterList/*"))
            elif d.tag == "AuPluginDevice": f["plugin.au"] += 1
            elif d.tag in MX: f["dev.m4l"] += 1
            else: f["dev.builtin"] += 1
            sc = d.find(".//SideChain/OnOff/Manual")
            if sc is not None and sc.get("Value") == "true": f["dev.sidechain_on"] += 1
            if d.tag == "AuPluginDevice": f["plugin.au"] += 0
    for t in list(ls.find("Tracks")) + [ls.find("MainTrack")]:
        if t is None: continue
        ds = t.find("DeviceChain/DeviceChain/Devices")
        if ds is not None: devices(list(ds), 0, True)
    # ---------- song level
    sc = ls.findall("Scenes/Scene")
    f["song.scenes"] += len(sc)
    f["song.scene_named"] += sum(1 for s in sc if V(s, "Name"))
    f["song.scene_tempo"] += sum(1 for s in sc if T(s, "IsTempoEnabled"))
    f["song.scene_timesig"] += sum(1 for s in sc if T(s, "IsTimeSignatureEnabled"))
    f["song.scene_follow"] += sum(1 for s in sc if T(s, "FollowAction/FollowActionEnabled"))
    f["song.locators"] += len(ls.findall("Locators/Locators/Locator"))
    f["song.grooves"] += len(ls.findall("GroovePool/Grooves/Groove"))
    if T(ls, "Transport/LoopOn"): f["song.loop_on"] += 1
    if T(ls, "InKey"): f["song.in_key"] += 1
    if V(ls, "ScaleInformation/Name", "0") != "0" or V(ls, "ScaleInformation/Root", "0") != "0": f["song.scale_set"] += 1
    if len(ls.find("TuningSystems") or []) > 0: f["song.tuning_system"] += 1
    if V(ls, "GlobalQuantisation") != "4": f["song.global_quant_nondefault"] += 1
    if V(ls, "Annotation"): f["song.annotation"] += 1
    f["song.tempo"] = float(V(ls, "MainTrack/DeviceChain/Mixer/Tempo/Manual", 0) or 0)
    if F(ls, "MainTrack/DeviceChain/Mixer/GlobalGrooveAmount/Manual", 100) != 100: f["song.groove_amount"] += 1
    if V(ls, "ViewStates/MixerInArrangement") == "1": f["view.mixer_in_arrangement"] += 1
    f["view.track_header_width"] = float(V(ls, "TrackHeaderWidth", 0) or 0)
    f["view.main_doc"] = int(V(ls, "SelectedDocumentViewInMainWindow", -1) or -1)
    for k in ("ViewStateMainWindowClipDetailOpen","ViewStateMainWindowDeviceDetailOpen"):
        if T(ls, k): f["view." + k] += 1
    return f, dev_tags

def summary(path):
    d = json.load(open(path))["sets"]
    sets = collections.Counter(); tot = collections.Counter(); dev = collections.Counter(); devsets = collections.Counter()
    skip = ("song.tempo", "view.track_header_width", "view.main_doc", "rack.depth_max")
    for r in d.values():
        for k, v in r["f"].items():
            if k in skip or k.startswith("creator:"): continue
            if v: sets[k] += 1; tot[k] += v
        for k, v in r["dev"].items(): dev[k] += v; devsets[k] += 1
    return {"sets_scanned": len(d), "features": {k: {"sets": sets[k], "total": tot[k]} for k in sorted(sets)},
            "devices": {k: {"sets": devsets[k], "total": v} for k, v in dev.most_common()}}

if __name__ == "__main__" and sys.argv[1] == "--summary":
    json.dump(summary(sys.argv[2]), sys.stdout, indent=1); sys.exit(0)
if __name__ == "__main__":
    out = {"sets": {}, "fail": []}
    for p in open(sys.argv[1]).read().splitlines():
        try:
            f, d = scan(p); out["sets"][p] = {"f": f, "dev": d}
        except Exception as e:
            import traceback; out["fail"].append([p, repr(e)])
    json.dump(out, open(sys.argv[2], "w"))
    print(len(out["sets"]), "ok,", len(out["fail"]), "failed", out["fail"][:3])
