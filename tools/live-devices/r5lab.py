"""R5lab: the render-parity round 5 test set (docs/tests/render-parity/report.md §3f).

Built from the device XML of two scratch-copied parity sets (P4: Simpler, Operator; P5: Auto Filter,
Corpus) with our own samples and notes, so Live and 3DAW's importer read the same file. Every test
is a MIDI track; audio effects get a noise or impulse Simpler in front. All test signals peak at
-12 dBFS, and the set's Main is stored at -inf (set and read back in Live before any playback too).
Only `.als` values are read and our own signals are written: no Live code or data is used.

usage: python3 r5lab.py <P4.als> <P5.als> <out_dir>
       writes <out_dir>/R5 Project/R5lab.als (+ Samples/) and <out_dir>/tests.json"""
import xml.etree.ElementTree as ET, gzip, sys, os, copy, json, collections, struct
import numpy as np

def wr(path, x, sr):
    x = np.asarray(x, dtype='<f4'); data = x.tobytes()
    hdr = b'RIFF' + struct.pack('<I', 36 + len(data)) + b'WAVEfmt ' + struct.pack('<IHHIIHH', 16, 3, 1, sr, sr * 4, 4, 32)
    open(path, 'wb').write(hdr + b'data' + struct.pack('<I', len(data)) + data)

def load(path):
    raw = open(path, 'rb').read()
    return ET.ElementTree(ET.fromstring(gzip.decompress(raw) if raw[:2] == b'\x1f\x8b' else raw))

src4, src5, out = sys.argv[1], sys.argv[2], sys.argv[3]
proj = os.path.join(out, 'R5 Project'); smp = os.path.join(proj, 'Samples')
os.makedirs(smp, exist_ok=True); os.makedirs(os.path.join(proj, 'Ableton Project Info'), exist_ok=True)
SR = 48000; PK = 10 ** (-12 / 20)

# ---- samples (peak -12 dBFS)
n = 30 * SR
t = np.arange(n) / SR
sine = PK * np.sin(2 * np.pi * 250 * t)
rng = np.random.default_rng(1234)
noise = rng.uniform(-PK, PK, n)
imp = np.zeros(3 * SR); imp[480] = PK
samples = {'sine250': sine, 'noise': noise, 'click': imp}
for k, x in samples.items():
    wr(os.path.join(smp, k + '.wav'), x.astype(np.float32), SR)

p4 = load(src4); root = p4.getroot(); ls = root.find('LiveSet')
p5 = load(src5).getroot()
tracks_el = ls.find('Tracks')
orig = list(tracks_el)
def devices_of(tr): return tr.find('DeviceChain/DeviceChain/Devices')
midi_t = next(tr for tr in orig if tr.tag == 'MidiTrack' and any(d.tag == 'Operator' for d in devices_of(tr)))
OP = copy.deepcopy(next(d for d in devices_of(midi_t) if d.tag == 'Operator'))
SIMPLER = copy.deepcopy(next(root.iter('OriginalSimpler')))
AUTOF = copy.deepcopy(next(p5.iter('AutoFilter')))
CORPUS = [copy.deepcopy(c) for c in p5.iter('Corpus')]
for d in [OP, SIMPLER, AUTOF] + CORPUS:
    for e in list(d.iter()):
        for k in list(e):
            if k.tag == 'KeyMidi': e.remove(k)

next_id = [int(ls.find('NextPointeeId').get('Value')) + 1000]
def renumber(el):
    for e in el.iter():
        if 'Id' in e.attrib:
            try: v = int(e.get('Id'))
            except ValueError: continue
            if v >= 100:
                e.set('Id', str(next_id[0])); next_id[0] += 1

def setv(el, path, v):
    x = el.find(path)
    if x is None: raise KeyError(path)
    m = x.find('Manual') if x.find('Manual') is not None else x
    if isinstance(v, bool): v = 'true' if v else 'false'
    m.set('Value', str(v))

def simpler(sample, **kw):
    s = copy.deepcopy(SIMPLER)
    parts = s.find('Player/MultiSampleMap/SampleParts')
    p = copy.deepcopy(parts[0])
    for c in list(parts): parts.remove(c)
    parts.append(p)
    x = samples[sample]; nfr = len(x)
    for rg, lo, hi in (('KeyRange', 0, 127), ('VelocityRange', 1, 127)):
        r = p.find(rg)
        for tag, v in (('Min', lo), ('Max', hi), ('CrossfadeMin', lo), ('CrossfadeMax', hi)): r.find(tag).set('Value', str(v))
    p.find('Name').set('Value', sample)
    p.find('RootKey').set('Value', '60'); p.find('Detune').set('Value', '0'); p.find('Volume').set('Value', '1')
    p.find('Panorama').set('Value', '0'); p.find('SampleStart').set('Value', '0'); p.find('SampleEnd').set('Value', str(nfr - 1))
    for lp, mode in (('SustainLoop', 0), ('ReleaseLoop', 3)):
        l = p.find(lp); l.find('Start').set('Value', '0'); l.find('End').set('Value', str(nfr - 1)); l.find('Mode').set('Value', str(mode))
    fr = p.find('SampleRef/FileRef')
    fr.find('RelativePathType').set('Value', '3')
    fr.find('RelativePath').set('Value', f'Samples/{sample}.wav')
    fr.find('Path').set('Value', os.path.join(smp, sample + '.wav'))
    fr.find('Type').set('Value', '1')
    fr.find('LivePackName').set('Value', ''); fr.find('LivePackId').set('Value', '')
    fr.find('OriginalFileSize').set('Value', str(os.path.getsize(os.path.join(smp, sample + '.wav'))))
    fr.find('OriginalCrc').set('Value', '0')
    p.find('SampleRef/DefaultDuration').set('Value', str(nfr)); p.find('SampleRef/DefaultSampleRate').set('Value', str(SR))
    wm = p.find('SampleWarpProperties/WarpMarkers')
    if wm is not None and len(wm) >= 2:
        wm[1].set('SecTime', str(0.03125 / 2)); wm[1].set('BeatTime', '0.03125')
    # neutral sound: 0 dB, no velocity, filter off, flat envelope, no Time < Key
    base = {'VolumeAndPan/Volume': 0, 'VolumeAndPan/VolumeVelScale': 0, 'VolumeAndPan/Panorama': 0, 'Filter/IsOn': False,
            'VolumeAndPan/Envelope/AttackTime': 0.1, 'VolumeAndPan/Envelope/AttackSlope': 0,
            'VolumeAndPan/Envelope/DecayTime': 600, 'VolumeAndPan/Envelope/SustainLevel': 1,
            'VolumeAndPan/Envelope/ReleaseTime': 50, 'VolumeAndPan/Envelope/ReleaseSlope': 1, 'VolumeAndPan/Envelope/DecaySlope': 1,
            'Globals/EnvScale/EnvTimeKeyScale': 0, 'Globals/EnvScale/EnvTime': 0, 'Pitch/TransposeKey': 0,
            'Filter/Slot/Value/SimplerFilter/ModByPitch': 0, 'Filter/Slot/Value/SimplerFilter/ModByVelocity': 0,
            'Filter/Slot/Value/SimplerFilter/Envelope/IsOn': False, 'Globals/SpreadAmount': 0}
    base.update(kw)
    for k, v in base.items(): setv(s, k, v)
    return s

def operator(**kw):
    o = copy.deepcopy(OP)
    base = {'Globals/Volume': 1, 'Globals/Panorama': 0, 'Globals/Tone': 0.7, 'Globals/SpreadAmount': 0, 'Globals/Transpose': 0,
            'Lfo/LfoOn': False, 'PitchEnv/PitchEnvOn': False, 'Filter/OnOff': False, 'EnvScale/EnvTime': 0,
            'EnvScale/EnvTimeKeyScale': 0, 'Shaper/Type': 0, 'Globals/RetriggerMode': False}
    for i in range(4):
        q = f'Operator.{i}/'
        base.update({q + 'IsOn': True, q + 'Volume': 0.01, q + 'Tune/Coarse': 1, q + 'Tune/Fine': 0, q + 'Tune/FixedFrequencyOn': False,
                     q + 'Envelope/AttackTime': 0.1, q + 'Envelope/AttackLevel': 0.00031622799, q + 'Envelope/DecayLevel': 1,
                     q + 'Envelope/SustainLevel': 1, q + 'Envelope/DecayTime': 600, q + 'Envelope/ReleaseTime': 50,
                     q + 'Envelope/LoopMode': 0, q + 'VelScale': 0, q + 'KeyScale': 0, q + 'WaveForm': 0, q + 'Feedback': 0,
                     q + 'LfoOn': False, q + 'PitchEnvOn': False, q + 'Phase': 0, q + 'Retrigger': True})
    base.update(kw)
    for k, v in base.items(): setv(o, k, v)
    return o

def autofilter(**kw):
    a = copy.deepcopy(AUTOF)
    for k, v in kw.items(): setv(a, k, v)
    return a

# ---- tests: (name, devices, notes[(beat, dur, key, vel)])
T = []
def add(name, devs, notes): T.append((name, devs, notes))
keys = list(range(24, 109, 6))
add('S01 key sweep', [simpler('sine250')], [(2 * i, 1, k, 100) for i, k in enumerate(keys)])
env = lambda s, extra={}: dict({'VolumeAndPan/Envelope/AttackTime': 300, 'VolumeAndPan/Envelope/AttackSlope': s,
                                'VolumeAndPan/Envelope/DecayTime': 300, 'VolumeAndPan/Envelope/DecaySlope': s,
                                'VolumeAndPan/Envelope/SustainLevel': 0.1, 'VolumeAndPan/Envelope/ReleaseTime': 300,
                                'VolumeAndPan/Envelope/ReleaseSlope': s}, **extra)
for i, s in enumerate((-1, -0.5, 0, 0.5, 1)):
    add(f'S{2 + i:02d} slope {s:+}', [simpler('sine250', **env(s))], [(0, 4, 60, 100), (6, 4, 72, 100)])
for i, a in enumerate((-50, 30, 100)):
    e = env(1, {'VolumeAndPan/Envelope/AttackTime': 50, 'Globals/EnvScale/EnvTimeKeyScale': a})
    add(f'S{7 + i:02d} timekey {a}', [simpler('sine250', **e)], [(4 * j, 2, k, 100) for j, k in enumerate((36, 48, 60, 72, 84))])
vels = [1, 10, 20, 32, 45, 64, 70, 80, 96, 110, 127]
for i, a in enumerate((0.2, 0.5, 1.0)):
    add(f'S{10 + i:02d} vel {a}', [simpler('sine250', **{'VolumeAndPan/VolumeVelScale': a})], [(2 * j, 1, 60, v) for j, v in enumerate(vels)])
F = 'Filter/Slot/Value/SimplerFilter/'
flt = [('LP12', 0, False, 1000, 0.3), ('LP24', 0, True, 1000, 0.3), ('HP12', 1, False, 1000, 0.3), ('HP24', 1, True, 1000, 0.3),
       ('BP12', 2, False, 1000, 0.3), ('BP24', 2, True, 1000, 0.3), ('NO12', 3, False, 1000, 0.3), ('MO12', 4, False, 1000, 0.3),
       ('LP12 250', 0, False, 250, 0.3), ('LP12 4k', 0, False, 4000, 0.3), ('LP12 r0', 0, False, 1000, 0), ('LP12 r09', 0, False, 1000, 0.9)]
for i, (nm, ty, sl, fq, rs) in enumerate(flt):
    add(f'S{13 + i:02d} filt {nm}', [simpler('noise', **{'Filter/IsOn': True, F + 'Type': ty, F + 'Slope': sl, F + 'Freq': fq, F + 'Res': rs, F + 'X': 0.5 if ty == 4 else 0, F + 'CircuitLpHp': 0, F + 'CircuitBpNoMo': 0})], [(0, 8, 60, 100)])
add('S25 filt key', [simpler('noise', **{'Filter/IsOn': True, F + 'Type': 0, F + 'Slope': False, F + 'Freq': 1000, F + 'Res': 0.3, F + 'ModByPitch': 1})], [(0, 3, 48, 100), (4, 3, 60, 100), (8, 3, 72, 100)])
add('S26 filt vel', [simpler('noise', **{'Filter/IsOn': True, F + 'Type': 0, F + 'Slope': False, F + 'Freq': 1000, F + 'Res': 0.3, F + 'ModByVelocity': 1})], [(0, 3, 60, 32), (4, 3, 60, 64), (8, 3, 60, 127)])
# Operator: weak modulation (all four at -40 dB), inharmonic ratios A 1, B 2.74, C 1.61, D 4.52
rat = {0: (1, 0), 1: (2, 370), 2: (1, 610), 3: (4, 130)}
weak = {f'Operator.{i}/Tune/Coarse': c for i, (c, f) in rat.items()}
weak.update({f'Operator.{i}/Tune/Fine': f for i, (c, f) in rat.items()})
for a in (0, 1, 2, 3, 6, 10):
    add(f'O{a:02d} alg {a}', [operator(**dict(weak, **{'Globals/Algorithm': a}))], [(0, 8, 60, 100)])
# single operator pairs on alg 0 are not needed: the weak test resolves first- and second-order links
tone = {'Globals/Algorithm': 0, 'Operator.0/Volume': 0.25, 'Operator.1/Volume': 0.25, 'Operator.2/IsOn': False, 'Operator.3/IsOn': False}
for i, tn in enumerate((0, 0.25, 0.5, 0.75, 1.0)):
    add(f'O{20 + i} tone {tn}', [operator(**dict(tone, **{'Globals/Tone': tn}))], [(0, 3, 36, 100), (4, 3, 60, 100), (8, 3, 84, 100)])
tm = {'Globals/Algorithm': 10, 'Operator.0/Volume': 0.25, 'Operator.1/IsOn': False, 'Operator.2/IsOn': False, 'Operator.3/IsOn': False,
      'Operator.0/Envelope/DecayTime': 500, 'Operator.0/Envelope/SustainLevel': 0.00031622799, 'Operator.0/Envelope/ReleaseTime': 500,
      'Operator.0/Envelope/AttackTime': 100}
for i, tv in enumerate((-50, 0, 50)):
    add(f'O{30 + i} time {tv}', [operator(**dict(tm, **{'EnvScale/EnvTime': tv}))], [(0, 3, 60, 100), (6, 3, 84, 100)])
# Operator decay/release slopes (Operator's envelopes have them too)
for i, s in enumerate((0, 0.5)):
    add(f'O{33 + i} slope {s}', [operator(**dict(tm, **{'Operator.0/Envelope/DecaySlope': s, 'Operator.0/Envelope/ReleaseSlope': s,
        'Operator.0/Envelope/SustainLevel': 0.1}))], [(0, 3, 60, 100)])
# Auto Filter on noise: P5's setting, then LFO off, types, cutoffs, resonance
lfo_off = {'Lfo/IsOn': False, 'LfoAmount': 0}
add('A01 P5 setting', [simpler('noise'), autofilter()], [(0, 16, 60, 100)])
af = [('LP24', 0, True), ('HP24', 1, True), ('BP24', 2, True), ('NO24', 3, True), ('MO24', 4, True), ('BP12', 2, False), ('LP12', 0, False)]
for i, (nm, ty, sl) in enumerate(af):
    add(f'A{2 + i:02d} {nm}', [simpler('noise'), autofilter(**dict(lfo_off, **{'FilterType': ty, 'Slope': sl}))], [(0, 8, 60, 100)])
for i, c in enumerate((50, 100, 120)):
    add(f'A{9 + i:02d} BP24 cut {c}', [simpler('noise'), autofilter(**dict(lfo_off, **{'Cutoff': c}))], [(0, 8, 60, 100)])
add('A12 BP24 res 0.5', [simpler('noise'), autofilter(**dict(lfo_off, **{'Resonance': 0.5}))], [(0, 8, 60, 100)])
add('A13 LP24 res 0.5', [simpler('noise'), autofilter(**dict(lfo_off, **{'Resonance': 0.5, 'FilterType': 0}))], [(0, 8, 60, 100)])
add('A14 sine LFO', [simpler('noise'), autofilter(**{'Lfo/Type': 0, 'Lfo/Quantize': False, 'Lfo/Spin': 0, 'Lfo/Phase': 0})], [(0, 16, 60, 100)])
# Corpus: P5's three settings on clean impulses (one click every 2 beats, 4 clicks)
for i, c in enumerate(CORPUS):
    add(f'C{1 + i:02d} corpus P5 {i}', [simpler('click'), copy.deepcopy(c)], [(2 * j, 0.5, 60, 100) for j in range(4)])
# Corpus: one control at a time from P5's second instance (Beam, no LFO)
cvar = [('Decay', 0.2), ('Decay', 0.8), ('FreqDamping', -0.5), ('FreqDamping', 0.5), ('ExcitationX', 0.2), ('ListeningXL', 0.4),
        ('ListeningXR', 0.6), ('DryWet', 0), ('DryWet', 1), ('Drive', 0), ('Drive', 1), ('AmpFreq', -0.5), ('AmpFreq', 0.5),
        ('Radius', 0.2), ('Radius', 0.8), ('Ratio', 0.2), ('Ratio', 0.8), ('Inharmonics', 0.5), ('Frequency', 0.2), ('Frequency', 0.8),
        ('ResonatorQuality', 0), ('ResonatorQuality', 3)] + [('ResonanceType', k) for k in range(1, 7)]
for i, (k, v) in enumerate(cvar):
    c = copy.deepcopy(CORPUS[1]); setv(c, k, v)
    add(f'C{10 + i:02d} corpus {k} {v}', [simpler('click'), c], [(2 * j, 0.5, 60, 100) for j in range(2)])
END = max(b + d for _, _, ns in T for b, d, _, _ in ns) + 6

# ---- build the tracks
# keep the return tracks: every track's sends must match the set's returns, or Live refuses the
# set as corrupt ("more send knobs than set has returns") and blocks on a modal error
returns = [tr for tr in orig if tr.tag == 'ReturnTrack']
for tr in orig:
    if tr.tag != 'ReturnTrack': tracks_el.remove(tr)
def make_track(name, devs, notes, tid):
    tr = copy.deepcopy(midi_t)
    tr.set('Id', str(tid))
    nm = tr.find('Name')
    nm.find('EffectiveName').set('Value', name); nm.find('UserName').set('Value', name)
    dl = devices_of(tr)
    for d in list(dl): dl.remove(d)
    for d in devs: dl.append(copy.deepcopy(d))
    mx = tr.find('DeviceChain/Mixer')
    setv(mx, 'Volume', 1); setv(mx, 'Pan', 0); setv(mx, 'Speaker', True); setv(mx, 'SoloSink', False) if mx.find('SoloSink') is not None else None
    for s in mx.iter('Send'):
        s.find('Manual').set('Value', '0.0003162277571')
    env = tr.find('AutomationEnvelopes/Envelopes')
    if env is not None:
        for e in list(env): env.remove(e)
    for tl in tr.iter('TakeLanes'):
        inner = tl.find('TakeLanes')
        if inner is not None:
            for x in list(inner): inner.remove(x)
    for cs in tr.iter('ClipSlot'):
        v = cs.find('ClipSlot/Value')
        if v is not None:
            for x in list(v): v.remove(x)
    ev = tr.find('DeviceChain/MainSequencer/ClipTimeable/ArrangerAutomation/Events')
    clips = ev.findall('MidiClip')
    for c in clips[1:]: ev.remove(c)
    c = clips[0]; c.set('Time', '0')
    c.find('CurrentStart').set('Value', '0'); c.find('CurrentEnd').set('Value', str(END))
    lp = c.find('Loop')
    for p, v in (('LoopStart', 0), ('LoopEnd', END), ('StartRelative', 0), ('OutMarker', END), ('HiddenLoopStart', 0), ('HiddenLoopEnd', END)):
        lp.find(p).set('Value', str(v))
    lp.find('LoopOn').set('Value', 'false')
    c.find('Name').set('Value', name)
    env = c.find('Envelopes/Envelopes')
    if env is not None:
        for e in list(env): env.remove(e)
    kts = c.find('Notes/KeyTracks')
    for k in list(kts): kts.remove(k)
    by = collections.defaultdict(list)
    for i, (t0, d, k, v) in enumerate(notes): by[k].append((t0, d, v, i + 1))
    kid = 0
    for k in sorted(by):
        kt = ET.SubElement(kts, 'KeyTrack', Id=str(kid)); kid += 1
        ns = ET.SubElement(kt, 'Notes')
        for t0, d, v, nid in by[k]:
            ET.SubElement(ns, 'MidiNoteEvent', Time=str(t0), Duration=str(d), Velocity=str(v), VelocityDeviation='0',
                          OffVelocity='64', Probability='1', IsEnabled='true', NoteId=str(nid))
        ET.SubElement(kt, 'MidiKey', Value=str(k))
    c.find('Notes/NoteIdGenerator/NextId').set('Value', str(len(notes) + 1))
    c.find('Disabled').set('Value', 'false')
    renumber(tr)
    return tr
for i, (name, devs, notes) in enumerate(T):
    tracks_el.insert(i, make_track(name, devs, notes, 1000 + i))  # before the returns
for tr in ls.find('Tracks'):
    pass
ls.find('NextPointeeId').set('Value', str(next_id[0] + 10))
# master: Main to -inf in the file too (Live's own fader is set and read back before playing)
mm = ls.find('MainTrack') if ls.find('MainTrack') is not None else ls.find('MasterTrack')
setv(mm.find('DeviceChain/Mixer'), 'Volume', 0.0003162277571)
# returns: sends are off; mute them anyway
dst = os.path.join(proj, 'R5lab.als')
with gzip.open(dst, 'wb') as f: p4.write(f, encoding='utf-8', xml_declaration=True)
json.dump({'end_beats': END, 'tempo': 120, 'tests': [(nm, ns) for nm, _, ns in T]}, open(os.path.join(out, 'tests.json'), 'w'))
print(dst, len(T), 'tracks, end', END, 'beats')
