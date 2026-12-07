#!/usr/bin/env python3
"""R19: read-only structural dump of an FL Studio .flp (clean-room, D2/D25/D66).

Only the bytes FL Studio writes are read. Event ids and struct layouts follow public,
independently written documentation, chiefly PyFLP (github.com/demberto/PyFLP, GPL-3.0; docs at
pyflp.readthedocs.io). No PyFLP code is copied or imported; this is our own reading of its
documented layouts, checked against one real FL 20.0.5 project. Ids marked "?" are inferred
from that one file and need a second sample.

Prints a summary that is safe to share (counts, sizes, structure). Names and plug-in identities
are printed only with --names (a real project's output may hold the author's text: keep it out
of the repo).

    python3 -I flp_dump.py project.flp [--names] [--json out.json]
"""
import struct, sys, json, collections

# ---------------------------------------------------------------- container

def varint(b, i):
    v = s = 0
    while True:
        c = b[i]; i += 1
        v |= (c & 0x7F) << s; s += 7
        if not c & 0x80: return v, i

# Ids whose payload size breaks the range rule (flpdiff fl25-event-format.md: FL 25 writes 0xAC with 3 bytes).
FIXED_SIZE = {0xAC: 3}

def events(data):
    """(id, payload) pairs. id <64: 1 byte, <128: 2, <192: 4, else varint length + bytes."""
    i = 0
    while i < len(data):
        eid = data[i]; i += 1
        if eid in FIXED_SIZE: n = FIXED_SIZE[eid]
        elif eid < 64:    n = 1
        elif eid < 128: n = 2
        elif eid < 192: n = 4
        else:           n, i = varint(data, i)
        yield eid, data[i:i + n]; i += n

def read(path):
    b = open(path, 'rb').read()
    if b[:4] != b'FLhd': raise SystemExit('not an FLP (no FLhd)')
    hlen, = struct.unpack_from('<I', b, 4)
    fmt, nchan, ppq = struct.unpack_from('<hHH', b, 8)
    o = 8 + hlen
    if b[o:o + 4] != b'FLdt': raise SystemExit('no FLdt chunk')
    dlen, = struct.unpack_from('<I', b, o + 4)
    return dict(format=fmt, channels=nchan, ppq=ppq), b[o + 8:o + 8 + dlen]

def num(eid, p):
    if eid < 64: return p[0]
    if eid < 128: return struct.unpack('<H', p)[0]
    if eid < 192: return struct.unpack('<I', p)[0]
    return None

def text(p):
    """FL >= 11.5 writes UTF-16LE strings; the version string (199) stays ASCII."""
    try: return p.decode('utf-16-le').rstrip('\0')
    except UnicodeDecodeError: return p.decode('latin-1').rstrip('\0')

# ---------------------------------------------------------------- ids (PyFLP docs naming)

ID = dict(
    # project
    FL_VERSION=199, FL_BUILD=159, TEMPO=156, LOOP_ACTIVE=9, SHOW_INFO=10, MAIN_VOLUME_OLD=12,
    PAN_LAW=23, LICENSED=28, TIMESIG_NUM=17, TIMESIG_BEAT=18, CUR_PATTERN=67, CUR_GROUP=146,
    TITLE=194, COMMENTS=195, URL=197, DATA_PATH=202, GENRE=206, ARTISTS=207, TIMESTAMP=237,
    # channel
    CH_NEW=64, CH_TYPE=21, CH_NAME=203, CH_PLUGIN_NAME=201, CH_TARGET_INSERT=22,
    CH_SAMPLE_PATH=196, CH_LEVELS=219, CH_PARAMS=215, CH_ENVLFO=218, CH_TRACKING=228,
    CH_DELAY=209, CH_GROUP_NUM=145, DISPLAY_GROUP_NAME=231, CH_CHILDREN=94, CH_AUTOMATION=234,
    CH_ENABLED=0, CH_LOCKED=32, CH_ROOT=135, CH_LAYER_FLAGS=144, CH_SAMPLER_FLAGS=143, CH_CUTGROUP=132,
    PLUGIN_COLOR_OR_CH_COLOR=128, PLUGIN_ICON=155, CTRL_MIDI=226, CTRL_REMOTE=227, APDC=29,
    PAT_LENGTH=164, PAT_CHANNEL_IID=160, ARR_CURRENT=100, RACK_SWING=11, RACK_WINDOW_H=133,
    PAT_PLAY_TRUNCATED=30, PITCH=80, LICENSEE=200, TS_MARKER_NUM=33, TS_MARKER_DEN=34,
    # plug-in (channel generator or mixer slot)
    PLUGIN_WRAPPER=212, PLUGIN_DATA=213,
    # pattern
    PAT_NEW=65, PAT_NAME=193, PAT_NOTES=224, PAT_CONTROLLERS=223, PAT_COLOR=150,
    # arrangement / playlist (FL 20+)
    ARR_NEW=99, ARR_NAME=241, ARR_PLAYLIST=233, TRACK_DATA=238, TRACK_NAME=239,
    TIMEMARKER_POS=148, TIMEMARKER_NAME=205,
    # mixer
    MIXER_PARAMS=225, INS_FLAGS=236, INS_ROUTING=235, INS_INPUT=154, INS_OUTPUT=147,
    INS_NAME=204, INS_COLOR=149, SLOT_INDEX=98,
)
NAME = {v: k for k, v in ID.items()}

# PyFLP ChannelType. 2 = native generators *and* audio clips (an audio clip has SamplePath, no InternalName).
CHANNEL_TYPES = {0: 'sampler', 2: 'native', 3: 'layer', 4: 'instrument', 5: 'automation'}

def notes(p):
    """PatternID.Notes: 24-byte records (PyFLP Note struct)."""
    out = []
    for k in range(0, len(p) - len(p) % 24, 24):
        (pos, flags, rack, length, key, group, fine, _u, release, midich, pan, vel, modx, mody) = \
            struct.unpack_from('<IHHIHHBBBBBBBB', p, k)
        out.append(dict(pos=pos, flags=flags, channel=rack, length=length, key=key, group=group,
                        fine_pitch=fine, release=release, midi_ch=midich, pan=pan, vel=vel, mod_x=modx, mod_y=mody))
    return out

def playlist_record_size(p):
    """32 B (FL 12.9-20), 60 B (FL 21-24), 80 B (FL 25), 88 B (FL 26): pick the size for which every
    record carries pattern_base 0x5000 at bytes 4-5 (flpdiff flp-format-spec.md; PyFLP arrangement.py)."""
    for rec in (88, 80, 60, 32):
        if len(p) % rec == 0 and all(p[k + 4:k + 6] == b'\x00\x50' for k in range(0, len(p), rec)):
            return rec
    return 32

def playlist(p, rec=None):
    """ArrangementID.Playlist items."""
    rec = rec or playlist_record_size(p)
    out = []
    for k in range(0, len(p) - len(p) % rec, rec):
        pos, base, idx, length, rv, group = struct.unpack_from('<IHHIHH', p, k)
        s_off, e_off = struct.unpack_from('<ff', p, k + 24)
        muted = bool(struct.unpack_from('<H', p, k + 18)[0] & 0x2000)  # Monad FLParser
        kind = 'pattern' if idx > base else 'channel'  # idx <= base: audio/automation clip channel index
        out.append(dict(pos=pos, kind=kind, ref=(idx - base) if kind == 'pattern' else idx, length=length,
                        track=499 - rv, group=group, muted=muted, start_off=s_off, end_off=e_off))
    return out

def mixer_params(p):
    """MixerID.Params: 12-byte records: u32 ?, u8 param id, u8 ?, u16 (insert<<6 | slot), i32 value.
    Param ids (PyFLP mixer.py): 0 slot on, 1 slot mix, 64+n send level to insert n, 192 volume
    (12800 = 0 dB), 193 pan (+-6400), 194 stereo sep, 208-210 EQ gain, 216-218 EQ freq, 224-226 EQ Q."""
    out = []
    for k in range(0, len(p) - len(p) % 12, 12):
        _a, pid, _b, ch, val = struct.unpack_from('<IBBHi', p, k)
        out.append(((ch >> 6) & 0x7F, ch & 0x3F, pid, val))
    return out

# ---------------------------------------------------------------- walk

def dump(path, names=False):
    hdr, data = read(path)
    proj = dict(header=hdr, channels=[], patterns={}, arrangements=[], inserts=[], counts=collections.Counter())
    ch = pat = arr = None
    ins_routes, ins_out, slots, cur_ins = [], [], 0, 0
    for eid, p in events(data):
        proj['counts'][NAME.get(eid, eid)] += 1
        n = num(eid, p)
        if eid == ID['FL_VERSION']: hdr['version'] = p.rstrip(b'\0').decode('ascii', 'replace')
        elif eid == ID['TEMPO']: hdr['tempo_bpm'] = n / 1000
        elif eid == ID['TIMESIG_NUM']: hdr['ts_num'] = n
        elif eid == ID['TIMESIG_BEAT']: hdr['ts_beat'] = n
        elif eid == ID['CH_NEW']:
            ch = dict(index=n, type=None, target_insert=None, plugin=None, state_bytes=0, name=None, sample=None)
            proj['channels'].append(ch); pat = None
        elif eid == ID['CH_TYPE'] and ch is not None: ch['type'] = CHANNEL_TYPES.get(n, n)
        elif eid == ID['CH_TARGET_INSERT'] and ch is not None: ch['target_insert'] = n
        elif eid == ID['CH_PLUGIN_NAME'] and ch is not None and ch['plugin'] is None: ch['plugin'] = text(p)
        elif eid == ID['CH_NAME'] and ch is not None and ch['name'] is None: ch['name'] = text(p)
        elif eid == ID['CH_SAMPLE_PATH'] and ch is not None: ch['sample'] = text(p)
        elif eid == ID['PLUGIN_DATA'] and ch is not None and not ch['state_bytes']: ch['state_bytes'] = len(p)
        elif eid == ID['PAT_NEW']:
            pat = proj['patterns'].setdefault(n, dict(index=n, notes=[], name=None))
        elif eid == ID['PAT_NOTES'] and pat is not None: pat['notes'] += notes(p)
        elif eid == ID['PAT_NAME'] and pat is not None: pat['name'] = text(p)
        elif eid == ID['ARR_NEW']:
            arr = dict(index=n, name=None, items=[], tracks=0); proj['arrangements'].append(arr); ch = None
        elif eid == ID['ARR_NAME'] and arr is not None: arr['name'] = text(p)
        elif eid == ID['ARR_PLAYLIST'] and arr is not None: arr['record'] = playlist_record_size(p); arr['items'] += playlist(p)
        elif eid == ID['TRACK_DATA'] and arr is not None: arr['tracks'] += 1
        elif eid == ID['INS_ROUTING']: ins_routes.append([j for j, b in enumerate(p) if b])
        elif eid == ID['INS_OUTPUT']: ins_out.append(struct.unpack('<i', p)[0])
        elif eid == ID['SLOT_INDEX']: slots += 1
        elif eid == ID['MIXER_PARAMS']:
            mp = mixer_params(p); proj['mixer_params'] = len(mp)
            proj['mixer_param_ids'] = dict(collections.Counter(
                'slot' if pid < 64 else 'send' if pid < 192 else 'vol/pan/sep' if pid < 208 else 'eq' for _, _, pid, _ in mp))
        elif eid == ID['CH_AUTOMATION'] and ch is not None: ch['automation_points'] = struct.unpack_from('<I', p, 17)[0] if len(p) > 21 else 0
    proj['inserts'] = dict(count=len(ins_routes), slots=slots,
                           routed=[(i, r) for i, r in enumerate(ins_routes) if r and r != [0]],
                           to_master=sum(1 for r in ins_routes if r == [0]),
                           audio_out=sum(1 for o in ins_out if o >= 0))
    if not names:
        for c in proj['channels']:
            for k in ('name', 'plugin', 'sample'):
                if c[k] is not None: c[k] = f'<{len(c[k])} chars>'
        for pt in proj['patterns'].values():
            if pt['name']: pt['name'] = '<name>'
        for a in proj['arrangements']:
            if a['name']: a['name'] = '<name>'
    return proj

def summary(proj):
    h = proj['header']
    print(f"FL {h.get('version')}  PPQ {h['ppq']}  tempo {h.get('tempo_bpm')}  {h.get('ts_num')}/{h.get('ts_beat')}  "
          f"header channel count {h['channels']}")
    print(f"channels: {len(proj['channels'])}")
    for c in proj['channels']:
        print(f"  #{c['index']} {c['type']}  -> insert {c['target_insert']}  plugin {c['plugin']}  state {c['state_bytes']} B  name {c['name']}")
    for k, pt in sorted(proj['patterns'].items()):
        steps = sum(1 for n in pt['notes'] if n['length'] == 0)
        chans = sorted({n['channel'] for n in pt['notes']})
        print(f"pattern {k}: {len(pt['notes'])} notes ({steps} step-sequencer notes with length 0) on channels {chans}")
    for a in proj['arrangements']:
        print(f"arrangement {a['index']}: {len(a['items'])} playlist items ({a.get('record')} B records), {a['tracks']} track records")
        for it in a['items'][:10]:
            print(f"   {it}")
    i = proj['inserts']
    print(f"mixer: {i['count']} inserts, {i['slots']} slot records, {i['to_master']} route only to master, "
          f"{len(i['routed'])} route elsewhere, {i['audio_out']} with a hardware output; {proj.get('mixer_params')} param records {proj.get('mixer_param_ids')}")
    print('events by id:', dict(proj['counts'].most_common()))

if __name__ == '__main__':
    pr = dump(sys.argv[1], names='--names' in sys.argv)
    summary(pr)
    if '--json' in sys.argv:
        json.dump(pr, open(sys.argv[sys.argv.index('--json') + 1], 'w'), indent=1, default=str)
