"""R6beats: render-parity round 6 Beats probe set (docs/tests/render-parity/report.md §3h).

One audio track per probe, one warped Beats clip each, all from beat 0 (tempo 120). Built from an
audio track of a scratch-copied parity set (P2), with the set's return tracks kept so every
track's sends still match the returns. Only `.als` values are read; the signals are our own,
or copies of a parity set's media with a quiet 18.5–21 kHz noise band added (the "HF marker"):
the band carries no transients, and it makes the played source position trackable in sustained
tonal material (a slowed piano or 808 note is too periodic to track by itself).

usage: python3 r6beats.py <P2.als> <out_dir> [<media>...]
       media: absolute paths of parity media to mark (written as Samples/mark_<i>.wav)
       writes <out_dir>/R6 Project/R6beats.als (+ Samples/) and <out_dir>/tests.json"""
import xml.etree.ElementTree as ET, gzip, sys, os, copy, json, struct, subprocess, tempfile
import numpy as np

SR = 48000; PK = 10 ** (-12 / 20); END = 16  # beats per probe (8 s at 120 bpm)

def wr(path, x, sr):
    x = np.asarray(x, dtype='<f4')
    if x.ndim == 1: x = x[None]
    data = x.T.tobytes(); ch = x.shape[0]
    hdr = b'RIFF' + struct.pack('<I', 36 + len(data)) + b'WAVEfmt ' + struct.pack('<IHHIIHH', 16, 3, ch, sr, sr * 4 * ch, 4 * ch, 32)
    open(path, 'wb').write(hdr + b'data' + struct.pack('<I', len(data)) + data)

def rd_any(path):
    """Any audio file -> (channels x frames float64, rate), via afconvert (macOS)."""
    tmp = tempfile.mktemp(suffix='.wav')
    subprocess.run(['afconvert', '-f', 'WAVE', '-d', 'LEF32', path, tmp], check=True)
    b = open(tmp, 'rb').read(); os.remove(tmp)
    i = 12; fmt = data = None
    while i + 8 <= len(b):
        cid = b[i:i + 4]; n = struct.unpack('<I', b[i + 4:i + 8])[0]
        if cid == b'fmt ': fmt = struct.unpack('<HHIIHH', b[i + 8:i + 24])
        elif cid == b'data': data = b[i + 8:i + 8 + n]
        i += 8 + n + (n & 1)
    ch, sr = fmt[1], fmt[2]
    return np.frombuffer(data, '<f4').astype(np.float64).reshape(-1, ch).T, sr

def hf_band(n, sr, seed, level_db=-45.0):
    rng = np.random.default_rng(seed)
    X = np.fft.rfft(rng.standard_normal(n))
    f = np.fft.rfftfreq(n, 1 / sr)
    X[(f < 18500) | (f > 21000)] = 0
    y = np.fft.irfft(X, n)
    return y / np.sqrt(np.mean(y * y)) * 10 ** (level_db / 20)

def bursts(onsets_s, total_s, tau, seed):
    """Noise bursts with sharp attacks at onsets_s, each decaying with time constant tau."""
    rng = np.random.default_rng(seed)
    n = int(total_s * SR); x = np.zeros(n)
    for k, o in enumerate(onsets_s):
        i0 = int(o * SR); i1 = int(onsets_s[k + 1] * SR) if k + 1 < len(onsets_s) else n
        t = np.arange(i1 - i0) / SR
        x[i0:i1] = rng.uniform(-1, 1, i1 - i0) * np.exp(-t / tau)
    return PK * x / np.max(np.abs(x))

if __name__ == '__main__':
    src, out, media = sys.argv[1], sys.argv[2], sys.argv[3:]
    proj = os.path.join(out, 'R6 Project'); smp = os.path.join(proj, 'Samples')
    os.makedirs(smp, exist_ok=True); os.makedirs(os.path.join(proj, 'Ableton Project Info'), exist_ok=True)
    tree = ET.ElementTree(ET.fromstring(gzip.open(src).read())); root = tree.getroot(); ls = root.find('LiveSet')
    tracks_el = ls.find('Tracks'); orig = list(tracks_el)
    tmpl = next(t for t in orig if t.tag == 'AudioTrack' and any(
        c.find('IsWarped').get('Value') == 'true' for c in t.iter('AudioClip')))
    next_id = [int(ls.find('NextPointeeId').get('Value')) + 1000]

    def renumber(el):
        for e in el.iter():
            if 'Id' in e.attrib:
                try: v = int(e.get('Id'))
                except ValueError: continue
                if v >= 100: e.set('Id', str(next_id[0])); next_id[0] += 1

    sigs = {}  # name -> (path, frames, rate)
    def own(name, x, sr=SR):
        p = os.path.join(smp, name + '.wav'); wr(p, x, sr); sigs[name] = (p, x.shape[-1], sr)
    n3 = [0.0, 0.7, 1.5]
    own('n3', bursts(n3, 2.4, 0.25, 7))
    marks = []
    for i, m in enumerate(media):
        x, sr = rd_any(m)
        x = x + hf_band(x.shape[1], sr, 100 + i)[None]
        own(f'mark_{i}', x, sr); marks.append((f'mark_{i}', m))

    # probes: (name, sample, speed (source s per timeline s), loop mode, envelope)
    P = [('B01 n3 x0.5 bf', 'n3', 0.5, 2, 100), ('B02 n3 x0.5 fwd', 'n3', 0.5, 1, 100),
         ('B03 n3 x0.5 off', 'n3', 0.5, 0, 100), ('B04 n3 x0.85 bf', 'n3', 0.85, 2, 100),
         ('B05 n3 x1.4 bf', 'n3', 1.4, 2, 100), ('B06 n3 x0.5 bf env50', 'n3', 0.5, 2, 50)]
    speeds = json.loads(os.environ.get('R6_MARK_SPEEDS', '[]'))
    for i, (nm, m) in enumerate(marks):
        P.append((f'M{i:02d} mark {i}', nm, speeds[i] if i < len(speeds) else 0.853, 2, 100))
    for tr in orig:
        if tr.tag != 'ReturnTrack': tracks_el.remove(tr)

    def make(name, sample, speed, mode, envl, tid):
        tr = copy.deepcopy(tmpl); tr.set('Id', str(tid))
        nmel = tr.find('Name'); nmel.find('EffectiveName').set('Value', name); nmel.find('UserName').set('Value', name)
        dl = tr.find('DeviceChain/DeviceChain/Devices')
        for d in list(dl): dl.remove(d)
        mx = tr.find('DeviceChain/Mixer')
        mx.find('Volume/Manual').set('Value', '1'); mx.find('Pan/Manual').set('Value', '0')
        mx.find('Speaker/Manual').set('Value', 'true')
        for s in mx.iter('Send'): s.find('Manual').set('Value', '0.0003162277571')
        env = tr.find('AutomationEnvelopes/Envelopes')
        if env is not None:
            for e in list(env): env.remove(e)
        for cs in tr.iter('ClipSlot'):
            v = cs.find('ClipSlot/Value')
            if v is not None:
                for x in list(v): v.remove(x)
        ev = tr.find('DeviceChain/MainSequencer/Sample/ArrangerAutomation/Events')
        clips = list(ev)
        for c in clips[1:]: ev.remove(c)
        c = clips[0]; c.set('Time', '0')
        path, nfr, sr = sigs[sample]
        dur = nfr / sr
        b_end = dur / (speed * 0.5)  # beat where the source ends
        cend = min(END, b_end)
        c.find('CurrentStart').set('Value', '0'); c.find('CurrentEnd').set('Value', repr(cend))
        lp = c.find('Loop')
        for k, v in (('LoopStart', 0), ('LoopEnd', cend), ('StartRelative', 0), ('OutMarker', cend), ('HiddenLoopStart', 0), ('HiddenLoopEnd', cend)):
            lp.find(k).set('Value', repr(v))
        lp.find('LoopOn').set('Value', 'false')
        c.find('Name').set('Value', name); c.find('Disabled').set('Value', 'false')
        c.find('IsWarped').set('Value', 'true'); c.find('WarpMode').set('Value', '0')
        c.find('TransientResolution').set('Value', '6'); c.find('TransientLoopMode').set('Value', str(mode))
        c.find('TransientEnvelope').set('Value', str(envl))
        c.find('PitchCoarse').set('Value', '0'); c.find('PitchFine').set('Value', '0'); c.find('SampleVolume').set('Value', '1')
        c.find('Fade').set('Value', 'true')
        e = c.find('Envelopes/Envelopes')
        for x in list(e): e.remove(x)
        sr_ = c.find('SampleRef')
        for fr in [sr_.find('FileRef')] + list(sr_.iter('FileRef'))[1:]:
            fr.find('RelativePathType').set('Value', '3'); fr.find('RelativePath').set('Value', 'Samples/' + os.path.basename(path))
            fr.find('Path').set('Value', path); fr.find('Type').set('Value', '1')
            fr.find('LivePackName').set('Value', ''); fr.find('LivePackId').set('Value', '')
            fr.find('OriginalFileSize').set('Value', str(os.path.getsize(path))); fr.find('OriginalCrc').set('Value', '0')
        sc = sr_.find('SourceContext')
        for x in list(sc): sc.remove(x)
        sr_.find('DefaultDuration').set('Value', str(nfr)); sr_.find('DefaultSampleRate').set('Value', str(sr))
        wm = c.find('WarpMarkers')
        for x in list(wm): wm.remove(x)
        # Live's own form: a marker at the end plus a 1/32-beat slope marker after it
        for k, (st_, bt) in enumerate(((0.0, 0.0), (dur, b_end), (dur + 0.03125 * speed * 0.5, b_end + 0.03125))):
            ET.SubElement(wm, 'WarpMarker', Id=str(k), SecTime=repr(st_), BeatTime=repr(bt))
        on = c.find('Onsets/UserOnsets')
        for x in list(on): on.remove(x)
        c.find('Onsets/HasUserOnsets').set('Value', 'false')
        renumber(tr)
        return tr

    for i, p in enumerate(P):
        tracks_el.insert(i, make(*p, 2000 + i))
    ls.find('NextPointeeId').set('Value', str(next_id[0] + 10))
    mm = ls.find('MainTrack') if ls.find('MainTrack') is not None else ls.find('MasterTrack')
    mm.find('DeviceChain/Mixer/Volume/Manual').set('Value', '0.0003162277571')
    dst = os.path.join(proj, 'R6beats.als')
    with gzip.open(dst, 'wb') as f: tree.write(f, encoding='utf-8', xml_declaration=True)
    json.dump({'end_beats': END + 2, 'tempo': 120, 'probes': P, 'marks': marks, 'n3_onsets_s': n3},
              open(os.path.join(out, 'tests.json'), 'w'), indent=1)
    print(dst, len(P), 'probes')
