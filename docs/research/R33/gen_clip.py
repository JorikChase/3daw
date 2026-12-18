"""Self-generated 3-minute test clip (no third-party audio): 120 BPM, synth kick/snare/hat,
saw bass, triad pad, sine lead. Writes clip.wav (44.1 kHz stereo) and drums.wav (drums only),
plus truth.json with the exact beat times and drum-hit times."""
import json, sys
import numpy as np, soundfile as sf

SR, BPM, DUR = 44100, 120.0, 180.0
out = sys.argv[1]
n = int(SR * DUR); t = np.arange(n) / SR
rng = np.random.default_rng(7)
beat = 60.0 / BPM
mix = np.zeros(n); drums = np.zeros(n)
hits = []

def put(buf, start, sig):
    i = int(start * SR); j = min(n, i + len(sig)); buf[i:j] += sig[: j - i]

def kick():
    tt = np.arange(int(0.35 * SR)) / SR
    f = 45 + 110 * np.exp(-tt * 30)
    return 0.9 * np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-tt * 9)

def snare():
    tt = np.arange(int(0.2 * SR)) / SR
    return 0.45 * (rng.standard_normal(len(tt)) * np.exp(-tt * 22) + 0.6 * np.sin(2 * np.pi * 190 * tt) * np.exp(-tt * 30))

def hat():
    tt = np.arange(int(0.05 * SR)) / SR
    x = rng.standard_normal(len(tt)); x = np.diff(np.concatenate([[0], x]))
    return 0.15 * x * np.exp(-tt * 80)

nbeats = int(DUR / beat)
for b in range(nbeats):
    tb = b * beat
    if b % 4 in (0, 2):
        put(drums, tb, kick()); hits.append((tb, "kick"))
    if b % 4 in (1, 3):
        put(drums, tb, snare()); hits.append((tb, "snare"))
    for k in (0, 0.5):
        put(drums, tb + k * beat, hat()); hits.append((tb + k * beat, "hat"))

roots = [45, 41, 48, 43]  # A F C G (midi)
def mtof(m): return 440 * 2 ** ((m - 69) / 12)
bass = np.zeros(n); pad = np.zeros(n); lead = np.zeros(n)
notes = []
for bar in range(nbeats // 4):
    r = roots[bar % 4]; t0 = bar * 4 * beat
    for k in range(8):
        ts = t0 + k * beat / 2; L = int(beat / 2 * 0.9 * SR); tt = np.arange(L) / SR
        ph = (mtof(r - 12) * tt) % 1.0
        put(bass, ts, 0.25 * (2 * ph - 1) * np.exp(-tt * 3)); notes.append((ts, r - 12))
    L = int(4 * beat * SR); tt = np.arange(L) / SR
    third = 3 if bar % 4 in (0,) else 4
    for iv in (0, third, 7):
        put(pad, t0, 0.06 * np.sin(2 * np.pi * mtof(r + 12 + iv) * tt) * np.minimum(1, tt * 4))
    for k in range(4):
        m = r + 24 + [0, 7, 12, 7][k]; tl = t0 + k * beat; L = int(beat * 0.8 * SR); tt = np.arange(L) / SR
        put(lead, tl, 0.12 * np.sin(2 * np.pi * mtof(m) * tt) * np.exp(-tt * 2)); notes.append((tl, m))

mix = drums + bass + pad + lead
pk = np.max(np.abs(mix)) * 1.05
st = np.stack([mix, mix * 0.98], 1) / pk
sf.write(f"{out}/clip.wav", st.astype(np.float32), SR)
sf.write(f"{out}/drums.wav", (np.stack([drums, drums], 1) / pk).astype(np.float32), SR)
json.dump({"bpm": BPM, "beats": [b * beat for b in range(nbeats)], "hits": hits, "notes": notes}, open(f"{out}/truth.json", "w"))
print("wrote", out, n / SR, "s")
