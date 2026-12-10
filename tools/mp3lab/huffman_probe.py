import subprocess, json, sys
import os
H = os.environ.get('MP3LAB', './mp3lab')
TABLES = {1:2, 2:3, 3:3, 5:4, 6:4, 7:6, 8:6, 9:6, 10:8, 11:8, 12:8, 13:16, 15:16, 16:16, 24:16, 'A':0}
FILL = 44
J = 22

def run(probes, tag):
    with open(f'r_{tag}.txt', 'w') as f:
        for t, bits in probes:
            T, c1 = (0, 0) if t == 'A' else (t, 1)
            f.write(f'{T} {c1} {bits}\n')
    subprocess.run([H, 'probe', f'r_{tag}.txt', f'r_{tag}.mp3'], check=True)
    subprocess.run(['afconvert', '-f', 'WAVE', '-d', 'LEF32', f'r_{tag}.mp3', f'r_{tag}.wav'], check=True)
    subprocess.run([H, 'fit', f'r_{tag}.wav', str(len(probes)), f'r_{tag}.out'], check=True)
    res = []
    for line in open(f'r_{tag}.out'):
        v = line.split()
        res.append(([int(x) for x in v[:12]], float(v[12])))
    assert len(res) == len(probes)
    return res

def leaf(t, vals):
    if t == 'A':
        return tuple(abs(x) for x in vals[:4])
    a, b = abs(vals[0]), abs(vals[1])
    if t in (16, 24): a, b = min(a, 15), min(b, 15)
    return (a, b)

codes = {t: {} for t in TABLES}
front = [(t, '') for t in TABLES]
rnd = 0
while front:
    rnd += 1
    probes = []
    for t, f in front:
        probes.append((t, f + '1' * FILL))
        for j in range(J):
            probes.append((t, f + '1' * j + '0' + '1' * (FILL - j - 1)))
    res = run(probes, rnd)
    nxt = []
    bad = 0
    for i, (t, f) in enumerate(front):
        base = res[i * (J + 1)]
        if base[1] > 1e-3: bad += 1
        lb = leaf(t, base[0])
        diff = [leaf(t, res[i * (J + 1) + 1 + j][0]) != lb for j in range(J)]
        k = 0
        while k < J and diff[k]: k += 1
        if any(diff[k:]):
            print('non-contiguous', t, f, diff, file=sys.stderr)
        code = f + '1' * k
        if lb in codes[t] and codes[t][lb] != code:
            print('conflict', t, lb, codes[t][lb], code, file=sys.stderr)
        codes[t][lb] = code
        for m in range(k):
            nxt.append((t, f + '1' * m + '0'))
    print(f'round {rnd}: {len(front)} frontiers, {len(probes)} probes, bad fits {bad}', file=sys.stderr)
    front = nxt

for t in TABLES:
    c = codes[t]
    kraft = sum(2.0 ** -len(v) for v in c.values())
    n = 16 if t == 'A' else TABLES[t] ** 2
    print(f'table {t}: {len(c)}/{n} codes, kraft {kraft:.6f}, max len {max(len(v) for v in c.values())}', file=sys.stderr)
json.dump({str(t): {','.join(map(str, k)): v for k, v in c.items()} for t, c in codes.items()}, open('codes.json', 'w'), indent=0)
