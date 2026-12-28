#!/usr/bin/env python3
"""Write src/core/station_table.zig from the synth engine's own parameter list (D194).

    zig build synth-dump > dump.jsonl && python3 scripts/gen_station_table.py dump.jsonl

The table is checked in, so builds without the fetched engine have the same device, projects and UI.
Row order = the engine's parameter ids = the device's param indices saved in projects: never reorder.
"""
import json, math, sys, re

rows = [json.loads(l) for l in open(sys.argv[1])]
out = []
P = [r for r in rows if r["what"] == "param"]
assert [r["id"] for r in P] == list(range(len(P)))

def q(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'

def num(t):
    t = t.strip()
    if t in ("0s",): return 0.0, "s"
    m = re.match(r"^(?:[CA] : |1 : )?(-?[\d.]+)\s*(.*)$", t)
    if not m: return None, t
    v, u = float(m[1]), re.sub(r"\s*\(.*\)$", "", m[2])
    if u == "ms": v, u = v / 1000, "s"
    if u == "kHz": v, u = v * 1000, "Hz"
    return v, u

def near(a, b):
    return abs(a - b) <= max(0.012, abs(b) * 0.02)

def cls(r):
    """(class, factor): how an engine value reads in real units. See station.Class."""
    t = r["text"]
    if r["valtype"] != 2: return "int", 1
    xs = [r["min"] + (r["max"] - r["min"]) * i / 4 for i in range(5)]
    if t[4].endswith("dB") and t[0].startswith("-inf"): return "vol", 1
    vs = [num(x) for x in t]
    unit = next((u for v, u in reversed(vs) if v is not None), "")
    ok = lambda f: all(v is None or near(v, f(x)) for x, (v, u) in list(zip(xs, vs))[1:4])
    if unit == "Hz" and ok(lambda x: 440 * 2 ** (x / 12)): return "freq", 1
    if unit == "Hz" and ok(lambda x: 440 * 2 ** ((x - 69) / 12)): return "key", 1
    if unit in ("Hz", "s") and ok(lambda x: 2 ** x): return ("rate" if unit == "Hz" else "time"), 1
    if unit == "s" and vs[1][0] and vs[3][0]:  # exponential between its ends
        return "span", vs[4][0]
    k = {"%": "pct", "dB": "db", "semitones": "st", "cents": "cents", "Hz": "hz", "octaves": "oct"}.get(unit, "num")
    f = 1
    for x, (v, u) in zip(xs, vs):
        if v is not None and abs(x) > 1e-6 and v != 0: f = v / x
    f = round(f, 4)
    if k == "pct": f /= 100
    return k, f

# lists the engine shows as graphics or by number
WS = ["Off", "Soft", "Hard", "Asymmetric", "Sine", "Digital", "Soft Harmonic 2", "Soft Harmonic 3", "Soft Harmonic 4",
      "Soft Harmonic 5", "Full Wave", "Half Wave Positive", "Half Wave Negative", "Soft Rectifier", "Single Fold",
      "Double Fold", "West Coast Fold", "Additive 1+2", "Additive 1+3", "Additive 1+4", "Additive 1+5",
      "Additive 12345", "Additive Saw 3", "Additive Square 3", "Fuzz", "Fuzz Soft Clip", "Heavy Fuzz", "Fuzz Center",
      "Fuzz Soft Edge", "Sin+x", "Sin 2x + x", "Sin 3x + x", "Sin 7x + x", "Sin 10x + x", "2 Cycle", "7 Cycle",
      "10 Cycle", "2 Cycle Bound", "7 Cycle Bound", "10 Cycle Bound", "Medium", "OJD", "Soft Single Fold"]
FM = ["Off", "2 > 1", "3 > 2 > 1", "2 > 1 < 3"]
TWIST = ["Waveforms", "Waveshaper", "2-Operator FM", "Formant", "Harmonic", "Wavetable", "Chords", "Vowels",
         "Granular Cloud", "Filtered Noise", "Particle Noise", "Inharmonic String", "Modal Resonator", "Analog Kick",
         "Analog Snare", "Analog Hi-Hat"]
TWIST_P = {1: "Harmonics", 2: "Timbre", 3: "Morph", 4: "Aux Mix"} # their meaning follows the engine
def named(what, a, b, s):
    if s.endswith("ws_type") or (what, a, b) == ("fx", 25, 2): return WS
    if s.endswith("fm_switch"): return FM
    if (what, a, b) == ("osc", 10, 0): return TWIST
    return None

LET = "AB"
seen = {}
def fxname(k):
    return ["A Insert 1", "A Insert 2", "B Insert 1", "B Insert 2", "Send 1", "Send 2", "Global 1", "Global 2",
            "A Insert 3", "A Insert 4", "B Insert 3", "B Insert 4", "Send 3", "Send 4", "Global 3", "Global 4"][k]

def name(r):
    s, n = r["storage"], r["name"]
    m = re.match(r"fx(\d+)_(type|p(\d+))$", s)
    if m:
        k = fxname(int(m[1]) - 1)
        return f"{k} Type" if m[2] == "type" else f"{k} Param {int(m[3]) + 1}"
    if r["scene"] == 0:
        return {"volume": "Volume", "fx_disable": "Unused", "character": "Character"}.get(s, n)
    L = LET[r["scene"] - 1]
    b = s[2:]
    m = re.match(r"osc(\d)_(.*)$", b)
    if m:
        if m[2].startswith("param"): return f"{L} Osc {m[1]} Param {int(m[2][5:]) + 1}"
        return f"{L} Osc {m[1]} {n}"
    m = re.match(r"filter(\d)_", b)
    if m: return f"{L} Filter {m[1]} {n.replace('FEG Mod Amount', 'Env Amount')}"
    m = re.match(r"env(\d)_", b)
    if m: return f"{L} {('Amp', 'Filter')[int(m[1]) - 1]} Env {n.replace('Envelope ', '')}"
    m = re.match(r"lfo(\d+)_", b)
    if m:
        i = int(m[1])
        return f"{L} LFO {i + 1} {n}" if i < 6 else f"{L} Scene LFO {i - 5} {n}"
    n = {"f2_cf_is_offset": "Filter 2 Offset Mode", "f2_link_resonance": "Filter 2 Link Resonance", "pan2": "Width",
         "level_ring12": "Ring 1x2 Volume", "level_ring23": "Ring 2x3 Volume"}.get(b, n)
    return f"{L} {n.replace('Ring Modulation', 'Ring').replace('Velocity > VCA Gain', 'Velocity Sense').replace('VCA', 'Amp')}"

sets, order = {}, []
def choices(labels):
    key = tuple(labels)
    if key not in sets:
        sets[key] = f"c{len(sets)}"
        order.append(key)
    return "&" + sets[key]

# 3DAW's names for the two LFO types whose curve it draws itself (core/station_curves.zig)
OWN = {"Step Sequencer": "Steps", "MSEG": "Drawn"}

def ok_labels(r):
    return r["valtype"] == 0 and 1 < len(r["text"]) <= 64 and all(num(t)[0] is None or t[0] not in "-0123456789" for t in r["text"])

BAD_OSC, BAD_FX = {4}, {14, 29, 31}  # audio input; Airwindows, audio input, convolution: not wired up
def flt(x):
    return repr(round(float(x), 6))

body, names = [], set()
for r in P:
    k, f = cls(r)
    ch = "&.{}"
    s = r["storage"]
    lab = r["text"]
    if re.match(r"[ab]_lfo\d+_shape$", s): lab = [OWN.get(t, t) for t in lab]
    kind = {0: "int", 1: "sw", 2: "f"}[r["valtype"]]
    if s.endswith("_type") and s.startswith("fx"): lab = [t if i not in BAD_FX else "" for i, t in enumerate(lab)]
    if re.match(r"[ab]_osc\d_type", s): lab = [t if i not in BAD_OSC else "" for i, t in enumerate(lab)]
    lo, hi, d = r["min"], r["max"], r["def"]
    dyn = bool(re.match(r"(fx\d+_p\d+|[ab]_osc\d_param\d+)$", s))
    if dyn: kind, k, f, lo, hi, d = "unit", "num", 1, 0, 1, 0
    elif s == "fx_disable": kind, k, lo, hi, d = "off", "num", 0, 1, 0
    elif kind == "int" and ok_labels(r): ch = choices(lab)
    if s.endswith("subtype"): ch = "&.{}"
    if named("param", 0, 0, s): ch = choices(named("param", 0, 0, s)); assert len(named("param", 0, 0, s)) == hi - lo + 1, s
    n = name(r)
    assert n not in names, n
    names.add(n)
    body.append(f'    .{{ .name = {q(n)}, .kind = .{kind}, .class = .{k}, .k = {flt(f)}, .min = {flt(lo)}, .max = {flt(hi)}, .def = {flt(d)}, .choices = {ch}, .mod = {str(bool(r["mod"]) or dyn).lower()}, .voice = {str(bool(r["voice"])).lower()}, .sync = {str(bool(r["sync"])).lower()}, .scene = {r["scene"]} }}, // {r["id"]} {s}')

def dyntab(what, n, m):
    o = [f"pub const {what} = [{n}][{m}]T{{"]
    for t in range(n):
        o.append("    .{")
        used = {}
        for b in range(m):
            r = next(x for x in rows if x["what"] == what and x["a"] == t and x["b"] == b)
            if r["ctrltype"] == 0:
                o.append("        .{},")
                continue
            k, f = cls(r)
            nm = r["name"]
            used[nm] = used.get(nm, 0) + 1
            if used[nm] > 1: nm = f"{nm} {used[nm]}"
            kind = {0: "int", 1: "sw", 2: "f"}[r["valtype"]]
            lo, hi, d = r["min"], r["max"], r["def"]
            u = 0 if hi <= lo else (d - lo) / (hi - lo)
            ch = choices(r["text"]) if ok_labels(r) else "&.{}"
            if named(what, t, b, ""): ch = choices(named(what, t, b, "")); assert len(named(what, t, b, "")) == hi - lo + 1
            if what == "osc" and t == 10 and b in TWIST_P: nm = TWIST_P[b]
            o.append(f'        .{{ .name = {q(nm)}, .kind = .{kind}, .class = .{k}, .k = {flt(f)}, .min = {flt(lo)}, .max = {flt(hi)}, .def = {flt(u)}, .choices = {ch}, .mod = {str(bool(r["mod"])).lower()}, .sync = {str(bool(r["sync"])).lower()} }},')
        o.append("    },")
    o.append("};")
    return o

osc = dyntab("osc", 12, 7)
fx = dyntab("fx", 32, 12)
subs = [r for r in rows if r["what"] == "sub"]
st = [f"pub const subtypes = [{len(subs)}][]const []const u8{{"]
for r in sorted(subs, key=lambda x: x["a"]):
    l = []
    for t in r["text"]:
        if l and t == l[-1]: break
        l.append(t)
    st.append(f"    {choices(l) if len(l) > 1 else '&.{}'},")
st.append("};")
print("//! Generated by scripts/gen_station_table.py from the synth engine (Surge XT 1.4.1, GPL-3.0-or-later).\n//! Do not edit. Row index = device param index = engine parameter id.\nconst station = @import(\"station.zig\");\nconst E = station.Row;\nconst T = station.Dyn;\n")
for key in order: print(f"const {sets[key]} = [_][]const u8{{ {', '.join(q(x) for x in key)} }};")
print(f"\npub const engine = [{len(P)}]E{{")
print("\n".join(body))
print("};\n")
print("\n".join(osc) + "\n\n" + "\n".join(fx) + "\n\n" + "\n".join(st))
