"""Markdown tables from results.json (stdlib only): python3 -I make_tables.py results.json"""
import json, sys
d = json.load(open(sys.argv[1]))
cases = d["cases"]
modes = ["complex", "complex_pro", "beats", "hq"]
def f(v, n=2):
    return "–" if v is None else f"{v:.{n}f}"
for sig in ["pad", "tet19", "drums", "voice", "mix"]:
    rows = [c for c in cases if c["signal"] == sig]
    cols = ["ratio", "mode", "SC"]
    if "partials" in rows[0]: cols += ["¢ mean", "¢ max", "missed", "level dB"]
    if "f0_err_cents" in rows[0]: cols += ["f0 ¢ (ideal)"]
    if "transients" in rows[0]: cols += ["pre-echo HF dB (ideal)", "pre-echo LF dB (ideal)", "rise ms", "timing ms"]
    cols += ["CPU %"]
    print(f"\n### {sig}\n")
    print("| " + " | ".join(cols) + " |")
    print("|" + "---|" * len(cols))
    for c in sorted(rows, key=lambda c: (c["ratio"], modes.index(c["mode"]))):
        r = [f"{c['ratio']}×", c["mode"], f(c["spectral_convergence"], 3)]
        p = c.get("partials")
        if p: r += [f(p["cents_mean"]), f(p["cents_max"], 1), f"{p['missed']}/{p['count']}", f(p["level_err_db"])]
        if "f0_err_cents" in c: r += [f"{f(c['f0_err_cents'],1)} ({f(c['f0_ref_err_cents'],1)})"]
        t = c.get("transients")
        if t: r += [f"{f(t['pre_echo_db'],1)} ({f(t['pre_echo_ref_db'],1)})", f"{f(t['pre_echo_lf_db'],1)} ({f(t['pre_echo_lf_ref_db'],1)})", f(t["rise_ms"]), f(t["timing_err_ms"])]
        r += [f(c["cpu_pct_one_core"])]
        print("| " + " | ".join(r) + " |")
