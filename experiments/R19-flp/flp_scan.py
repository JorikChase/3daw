#!/usr/bin/env python3
"""R19: structure-only scan of an FL Studio .flp (clean-room, D2/D25).

Reads only the bytes FL Studio writes (chunk header + TLV event stream) as publicly documented
by PyFLP's docs (pyflp.readthedocs.io, "FLP format") and older community notes. Prints:
header fields, version string, an event-id histogram (count, payload sizes) and the order in
which ids first appear. Text payloads are NOT printed unless --text is given (the output of a
real project may hold names: keep it out of the repo).

    python3 -I flp_scan.py path/to/project.flp [--text] [--json out.json]
"""
import struct, sys, json, collections

def varint(b, i):
    v = s = 0
    while True:
        c = b[i]; i += 1
        v |= (c & 0x7F) << s; s += 7
        if not c & 0x80: return v, i

def events(data):
    i = 0
    while i < len(data):
        eid = data[i]; i += 1
        if eid < 64:    n = 1
        elif eid < 128: n = 2
        elif eid < 192: n = 4
        else:           n, i = varint(data, i)
        yield eid, data[i:i+n]; i += n

def read(path):
    b = open(path, 'rb').read()
    assert b[:4] == b'FLhd', 'not an FLP'
    hlen, = struct.unpack_from('<I', b, 4)
    fmt, nchan, ppq = struct.unpack_from('<hHH', b, 8)
    o = 8 + hlen
    assert b[o:o+4] == b'FLdt'
    dlen, = struct.unpack_from('<I', b, o + 4)
    return dict(format=fmt, channels=nchan, ppq=ppq, data_len=dlen), b[o+8:o+8+dlen]

def main():
    path = sys.argv[1]; show_text = '--text' in sys.argv
    hdr, data = read(path)
    hist = collections.OrderedDict()
    order = []
    for eid, p in events(data):
        h = hist.setdefault(eid, dict(count=0, sizes=collections.Counter()))
        h['count'] += 1; h['sizes'][len(p)] += 1
        if eid not in order: order.append(eid)
        if eid == 199:  # documented: FL version string (ASCII)
            hdr['version'] = p.rstrip(b'\0').decode('ascii', 'replace')
        if show_text and eid >= 192 and len(p) < 200:
            try: print(f'  text {eid}: {p.decode("utf-16-le").rstrip(chr(0))!r}')
            except Exception: pass
    print(json.dumps(hdr))
    print(f'{"id":>4} {"kind":5} {"count":>6}  sizes')
    for eid in sorted(hist):
        h = hist[eid]; k = 'byte' if eid < 64 else 'word' if eid < 128 else 'dword' if eid < 192 else 'data'
        sz = ', '.join(f'{s}x{c}' for s, c in h['sizes'].most_common(4))
        print(f'{eid:>4} {k:5} {h["count"]:>6}  {sz}')
    if '--json' in sys.argv:
        out = sys.argv[sys.argv.index('--json') + 1]
        json.dump(dict(header=hdr, first_seen=order,
                       hist={e: dict(count=h['count'], sizes=dict(h['sizes'])) for e, h in hist.items()}),
                  open(out, 'w'), indent=1)

if __name__ == '__main__': main()
