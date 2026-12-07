"""R18 round-trip check: parse each .als, re-serialise it in Live's own text style, compare bytes.

Proves (or disproves) that a tree-preserving writer can reproduce Live's XML exactly when nothing
changed, which is the base of the "patch mode" .als writer (R10 §2.4, R18 §4). Read-only.
Usage: python3 -I rt_check.py LIST_OF_ALS_PATHS.txt
"""
import gzip, sys, hashlib, xml.etree.ElementTree as ET
from xml.sax.saxutils import escape, quoteattr

def _ctl(v):
    return v.replace("\n", "&#x0A;").replace("\r", "&#x0D;").replace("\t", "&#x09;")

def esc_attr(v):
    if '"' in v and "'" not in v:  # Live switches to single quotes for JSON-like values (ViewData)
        return "'" + _ctl(v.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")) + "'"
    return '"' + _ctl(v.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")) + '"'

def ser(e, depth, out):
    ind = "\t" * depth
    attrs = "".join(f" {k}={esc_attr(v)}" for k, v in e.attrib.items())
    text = (e.text or "")
    if len(e) == 0 and text and not text.strip():  # emptied list: Live keeps its line break + indent
        out.append(f"{ind}<{e.tag}{attrs}>{text}</{e.tag}>\n"); return
    if len(e) == 0 and not text.strip():
        out.append(f"{ind}<{e.tag}{attrs} />\n"); return
    if len(e) == 0:
        out.append(f"{ind}<{e.tag}{attrs}>{escape(text)}</{e.tag}>\n"); return
    out.append(f"{ind}<{e.tag}{attrs}>\n")
    for c in e: ser(c, depth + 1, out)
    out.append(f"{ind}</{e.tag}>\n")

def roundtrip(raw):
    head, _, _ = raw.partition(b"\n")
    root = ET.fromstring(raw)
    out = [head.decode() + "\n"]
    ser(root, 0, out)
    return "".join(out).encode()

if __name__ == "__main__":
    same = diff = 0; first = None
    for p in open(sys.argv[1]).read().splitlines():
        raw = gzip.open(p).read()
        rt = roundtrip(raw)
        if rt == raw or rt.rstrip(b"\n") == raw.rstrip(b"\n"): same += 1
        else:
            diff += 1
            if first is None:
                i = next(i for i in range(min(len(rt), len(raw))) if rt[i] != raw[i]) if rt[:len(raw)] != raw[:len(rt)] else min(len(rt), len(raw))
                first = (p.rsplit("/", 1)[-1], raw[max(0, i - 80):i + 80], rt[max(0, i - 80):i + 80])
    print(f"byte-identical: {same}, different: {diff}")
    if first: print("first difference:", first)
