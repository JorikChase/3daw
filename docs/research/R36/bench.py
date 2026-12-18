"""R33 timing: htdemucs on CPU and MPS, Basic Pitch (ONNX), and drum-onset accuracy
from the separated drums stem vs. the mix, on the self-generated 3-minute clip."""
import json, sys, time
import numpy as np, soundfile as sf, torch

d = sys.argv[1]
res = {}
wav, sr = sf.read(f"{d}/clip.wav", dtype="float32")
truth = json.load(open(f"{d}/truth.json"))

from demucs.pretrained import get_model
from demucs.apply import apply_model

def sep(name, dev, shifts=1):
    m = get_model(name); m.eval()
    x = torch.from_numpy(wav.T.copy())[None]
    ref = x.mean(1).mean(); x = x - ref
    t0 = time.perf_counter()
    with torch.no_grad():
        y = apply_model(m, x, device=dev, shifts=shifts, split=True, overlap=0.25, progress=False)
    dt = time.perf_counter() - t0
    params = sum(p.numel() for p in m.parameters())
    return y[0].cpu().numpy(), list(m.sources), dt, params

for name, dev in [("htdemucs", "cpu"), ("htdemucs", "mps")]:
    try:
        y, srcs, dt, p = sep(name, dev)
        res[f"{name}/{dev}"] = {"seconds": round(dt, 1), "params_M": round(p / 1e6, 2), "rtf": round(dt / 180, 3)}
        if dev == "cpu":
            sf.write(f"{d}/sep_drums.wav", y[srcs.index("drums")].T, sr)
        print(name, dev, res[f"{name}/{dev}"], flush=True)
    except Exception as e:
        res[f"{name}/{dev}"] = f"error: {e}"; print(name, dev, e, flush=True)

# drum onsets: spectral-flux peak picking, matched to truth kick+snare hits (±50 ms)
def onsets(x, sr, hop=128):
    if x.ndim > 1: x = x.mean(1)
    N = 1024; w = np.hanning(N)
    fr = np.lib.stride_tricks.sliding_window_view(x, N)[::hop] * w
    S = np.log1p(100 * np.abs(np.fft.rfft(fr, axis=1)))
    fl = np.maximum(0, np.diff(S, axis=0)).sum(1)
    fl = (fl - fl.mean()) / (fl.std() + 1e-9)
    pk = [i for i in range(1, len(fl) - 1) if fl[i] > fl[i - 1] and fl[i] >= fl[i + 1] and fl[i] > 1.0]
    out, last = [], -1e9
    for i in pk:
        tt = (i + 1) * hop / sr + N / 2 / sr
        if tt - last > 0.03: out.append(tt); last = tt
    return np.array(out)

def score(est, ref):
    ref = np.array(ref); off = []; tp = 0
    for r in ref:
        k = np.argmin(np.abs(est - r)) if len(est) else None
        if k is not None and abs(est[k] - r) < 0.05: tp += 1; off.append((est[k] - r) * 1000)
    off = np.array(off)
    return {"recall": round(tp / len(ref), 3), "n_est": int(len(est)),
            "median_abs_ms": round(float(np.median(np.abs(off - np.median(off)))), 2) if len(off) else None,
            "p95_abs_ms": round(float(np.percentile(np.abs(off - np.median(off)), 95)), 2) if len(off) else None}

ks = [h[0] for h in truth["hits"] if h[1] in ("kick", "snare")]
res["onsets_mix"] = score(onsets(wav, sr), ks)
try:
    sd, _ = sf.read(f"{d}/sep_drums.wav", dtype="float32")
    res["onsets_sep_drums"] = score(onsets(sd, sr), ks)
except Exception as e:
    res["onsets_sep_drums"] = str(e)
dd, _ = sf.read(f"{d}/drums.wav", dtype="float32")
res["onsets_true_drums"] = score(onsets(dd, sr), ks)
print(res, flush=True)

# Basic Pitch (ONNX, CPU)
try:
    from basic_pitch.inference import predict, Model
    from basic_pitch import ICASSP_2022_MODEL_PATH
    import pathlib, glob
    cand = [p for p in glob.glob(str(pathlib.Path(ICASSP_2022_MODEL_PATH).parent) + "/*") if p.endswith(".onnx")]
    mp = cand[0] if cand else ICASSP_2022_MODEL_PATH
    mdl = Model(mp)
    t0 = time.perf_counter(); _, _, notes = predict(f"{d}/clip.wav", mdl); dt = time.perf_counter() - t0
    import os
    res["basic_pitch"] = {"seconds": round(dt, 1), "model": os.path.basename(mp), "model_bytes": os.path.getsize(mp), "notes": len(notes)}
except Exception as e:
    res["basic_pitch"] = f"error: {e}"
print(json.dumps(res, indent=1))
json.dump(res, open(f"{d}/results.json", "w"), indent=1)
