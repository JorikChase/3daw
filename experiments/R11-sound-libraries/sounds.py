#!/usr/bin/env python3
"""R11 experiment: search royalty-free sound libraries, keep licence + author, write a credits file.

Stdlib only (no deps -> no licence questions). Mirrors the proposed 3DAW source-plugin interface:
each library is a `Source` with search() -> [Sound], and every Sound carries a normalised
`Licence` record. See docs/research/R11-sound-libraries.md.

  python3 sounds.py search "kick drum" [-n 5] [--commercial] [--sources openverse,freesound]
  python3 sounds.py fetch 1 3            # download previews of results #1 and #3 into cache/
  python3 sounds.py credits 1 3 [--out CREDITS.md] [--title "My song"]

Freesound needs an API key in env FREESOUND_API_KEY (https://freesound.org/apiv2/apply/).
Without it, Freesound is skipped and only Openverse (no key) is searched.
"""
from __future__ import annotations

import argparse
import dataclasses as dc
import hashlib
import html
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
STATE = HERE / "out"
CACHE = HERE / "cache"
UA = "3DAW-R11-experiment/0.1 (+https://github.com/JorikChase/3daw; open-source DAW research)"


# ---------------------------------------------------------------- licence model (D34)

@dc.dataclass
class Licence:
    id: str              # normalised, SPDX-style: CC0-1.0, CC-BY-4.0, CC-BY-NC-4.0, PDM, Sampling+-1.0 ...
    url: str
    attribution: bool    # must credit author
    noncommercial: bool  # NC: no commercial release
    sharealike: bool     # SA: derivative must carry same licence
    noderivs: bool       # ND: may not be modified -> unusable in a mix
    known: bool = True

    @property
    def severity(self) -> str:
        """block = should not be exported at all; warn = export needs user OK; credit = credit only; ok"""
        if not self.known or self.noderivs:
            return "block"
        if self.noncommercial or self.sharealike:
            return "warn"
        if self.attribution:
            return "credit"
        return "ok"


def normalise_licence(code: str, version: str = "", url: str = "") -> Licence:
    """Accepts Openverse codes ('by', 'by-nc', 'cc0', 'pdm', 'sampling+'), Freesound names
    ('Attribution', 'Attribution NonCommercial', 'Creative Commons 0') or CC URLs."""
    c = (code or "").strip().lower()
    u = (url or "").strip()
    if u and not c:
        m = re.search(r"creativecommons\.org/(?:licenses|publicdomain)/([a-z+\-]+)/(\d\.\d)", u)
        if m:
            c, version = m.group(1), m.group(2)
    names = {"attribution": "by", "attribution noncommercial": "by-nc", "creative commons 0": "cc0",
             "noncommercial": "by-nc", "sampling+": "sampling+"}
    c = names.get(c, c)
    m = re.search(r"/(by(?:-nc)?(?:-sa|-nd)?|zero|sampling\+|mark)/(\d\.\d)", c)
    if m:  # code was itself a URL
        u, c, version = code, {"zero": "cc0", "mark": "pdm"}.get(m.group(1), m.group(1)), m.group(2)
    v = version or {"cc0": "1.0", "pdm": "1.0", "sampling+": "1.0"}.get(c, "")
    if c == "cc0":
        return Licence("CC0-1.0", u or "https://creativecommons.org/publicdomain/zero/1.0/", False, False, False, False)
    if c == "pdm":
        return Licence("PDM-1.0", u or "https://creativecommons.org/publicdomain/mark/1.0/", False, False, False, False)
    if c == "sampling+":
        # CC Sampling+ 1.0 (retired by CC): sampling/remix allowed incl. commercial, attribution required,
        # no verbatim redistribution of the whole work.
        return Licence("Sampling+-1.0", u or "https://creativecommons.org/licenses/sampling+/1.0/", True, False, False, False)
    if c.startswith("by"):
        parts = c.split("-")
        lid = "CC-" + "-".join(p.upper() for p in parts) + (f"-{v}" if v else "")
        return Licence(lid, u or f"https://creativecommons.org/licenses/{c}/{v}/", True,
                       "nc" in parts, "sa" in parts, "nd" in parts)
    return Licence(f"UNKNOWN({code})", u, True, True, False, False, known=False)


# ---------------------------------------------------------------- sound record

@dc.dataclass
class Sound:
    source: str          # plugin id: "openverse", "freesound"
    id: str              # id inside that source
    title: str
    author: str
    author_url: str
    page_url: str        # human landing page (credit link)
    preview_url: str     # streamable preview, no auth
    original_url: str    # full-quality file (may need OAuth)
    duration_s: float | None
    licence: Licence
    upstream: str = ""   # where the file really lives (Openverse aggregates Freesound/Jamendo/Wikimedia)
    bpm: float | None = None
    key: str | None = None

    def credit_line(self) -> str:
        via = f" via {self.upstream}" if self.upstream and self.upstream != self.source else ""
        return (f'"{self.title}" by {self.author} ({self.page_url}){via}, '
                f"licensed {self.licence.id} ({self.licence.url})")


def http_json(url: str, headers: dict | None = None) -> tuple[dict, dict]:
    req = urllib.request.Request(url, headers={"User-Agent": UA, **(headers or {})})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r), dict(r.headers)


# ---------------------------------------------------------------- source plugins

class Source:
    id = "base"
    needs_key: str | None = None

    def available(self) -> tuple[bool, str]:
        if self.needs_key and not os.environ.get(self.needs_key):
            return False, f"env {self.needs_key} not set"
        return True, ""

    def search(self, query: str, n: int, commercial_only: bool) -> list[Sound]:
        raise NotImplementedError


class Openverse(Source):
    """https://api.openverse.org — no key; anon limit 100/min, 1000/day (x-ratelimit-* headers)."""
    id = "openverse"
    upstreams = "freesound,wikimedia_audio"   # samples/SFX; add "jamendo" for full songs (--music)

    def search(self, query, n, commercial_only):
        # NB: don't use `category` — Openverse has category=null for all Freesound items, so
        # category=sound_effect silently drops them. Filter by upstream source instead.
        q = {"q": query, "page_size": min(n, 20), "source": self.upstreams}
        if commercial_only:
            q["license_type"] = "commercial,modification"
        data, hdr = http_json("https://api.openverse.org/v1/audio/?" + urllib.parse.urlencode(q))
        self.last_rate = {k: v for k, v in hdr.items() if k.lower().startswith("x-ratelimit")}
        out = []
        for r in data.get("results", []):
            lic = normalise_licence(r.get("license", ""), r.get("license_version", ""), r.get("license_url", ""))
            alt = (r.get("alt_files") or [{}])[0].get("url", "")
            out.append(Sound(
                source=self.id, id=r["id"], title=html.unescape(r.get("title") or "untitled"),
                author=r.get("creator") or "unknown", author_url=r.get("creator_url") or "",
                page_url=r.get("foreign_landing_url") or "", preview_url=r.get("url") or "",
                original_url=alt, duration_s=(r["duration"] / 1000) if r.get("duration") else None,
                licence=lic, upstream=r.get("source") or ""))
        return out


class Freesound(Source):
    """https://freesound.org/apiv2 — token auth for search + previews; OAuth2 only for originals.
    Limits 60/min, 2000/day. Key goes in the Authorization header, never in the URL/logs."""
    id = "freesound"
    needs_key = "FREESOUND_API_KEY"
    FIELDS = "id,name,username,url,license,duration,previews,download,bpm"  # untested: no key in env

    def search(self, query, n, commercial_only):
        q = {"query": query, "page_size": min(n, 150), "fields": self.FIELDS}
        if commercial_only:
            q["filter"] = 'license:("Attribution" OR "Creative Commons 0")'
        data, _ = http_json("https://freesound.org/apiv2/search/?" + urllib.parse.urlencode(q),
                            {"Authorization": "Token " + os.environ[self.needs_key]})
        out = []
        for r in data.get("results", []):
            lic = normalise_licence(r.get("license", "")) if "creativecommons" not in r.get("license", "") \
                else normalise_licence("", url=r["license"])
            user = r.get("username", "unknown")
            out.append(Sound(
                source=self.id, id=str(r["id"]), title=r.get("name", "untitled"), author=user,
                author_url=f"https://freesound.org/people/{user}/", page_url=r.get("url", ""),
                preview_url=(r.get("previews") or {}).get("preview-hq-ogg", ""),
                original_url=r.get("download", ""), duration_s=r.get("duration"), licence=lic,
                upstream="freesound", bpm=r.get("bpm")))
        return out


SOURCES = {s.id: s for s in (Openverse(), Freesound())}


# ---------------------------------------------------------------- commands

def cmd_search(a):
    wanted = [s.strip() for s in a.sources.split(",")]
    if a.music:
        SOURCES["openverse"].upstreams += ",jamendo"
    results: list[Sound] = []
    for sid in wanted:
        src = SOURCES[sid]
        ok, why = src.available()
        if not ok:
            print(f"[{sid}] skipped: {why} -> searching the remaining sources only", file=sys.stderr)
            continue
        t0 = time.perf_counter()
        try:
            got = src.search(a.query, a.n, a.commercial)
        except Exception as e:  # network/API errors must never crash the browser
            print(f"[{sid}] error: {e}", file=sys.stderr)
            continue
        ms = (time.perf_counter() - t0) * 1000
        extra = f"  rate: {getattr(src, 'last_rate', '')}" if getattr(src, "last_rate", None) else ""
        print(f"[{sid}] {len(got)} results in {ms:.0f} ms{extra}", file=sys.stderr)
        results += got
    # dedupe: Openverse re-indexes Freesound; prefer the direct source when both are on
    seen, uniq = set(), []
    for s in sorted(results, key=lambda s: s.source != "freesound"):
        k = s.page_url.rstrip("/").lower()
        if k and k in seen:
            continue
        seen.add(k)
        uniq.append(s)
    STATE.mkdir(exist_ok=True)
    (STATE / "last_search.json").write_text(json.dumps([dc.asdict(s) for s in uniq], indent=2))
    print(f"{'#':>2}  {'licence':<15} {'flag':<6} {'dur':>6}  {'source':<20} title — author")
    for i, s in enumerate(uniq, 1):
        dur = f"{s.duration_s:.1f}s" if s.duration_s else "?"
        src = s.source + (f"/{s.upstream}" if s.upstream and s.upstream != s.source else "")
        print(f"{i:>2}  {s.licence.id:<15} {s.licence.severity:<6} {dur:>6}  {src:<20} {s.title[:40]} — {s.author}")


def load_picks(idx: list[int]) -> list[Sound]:
    rows = json.loads((STATE / "last_search.json").read_text())
    picks = []
    for i in idx:
        r = rows[i - 1]
        r["licence"] = Licence(**r["licence"])
        picks.append(Sound(**r))
    return picks


def cmd_fetch(a):
    """Cache = content-addressed preview + sidecar licence record (the per-sample record of D34)."""
    for s in load_picks(a.items):
        key = hashlib.sha256(f"{s.source}:{s.id}".encode()).hexdigest()[:16]
        ext = Path(urllib.parse.urlparse(s.preview_url).path).suffix or ".bin"
        d = CACHE / s.source
        d.mkdir(parents=True, exist_ok=True)
        f = d / f"{key}{ext}"
        if not f.exists():
            req = urllib.request.Request(s.preview_url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=30) as r:
                f.write_bytes(r.read())
        rec = dc.asdict(s) | {"file": f.name, "quality": "preview",
                              "sha256": hashlib.sha256(f.read_bytes()).hexdigest(),
                              "fetched": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        (d / f"{key}.licence.json").write_text(json.dumps(rec, indent=2))
        print(f"cached {f.relative_to(HERE)} ({f.stat().st_size} B) + licence record")


def cmd_credits(a):
    picks = load_picks(a.items)
    warn = [s for s in picks if s.licence.severity in ("warn", "block")]
    lines = [f"# Credits — {a.title}", "",
             "Sounds used in this work (generated by 3DAW; one line per sound, D34).", ""]
    for s in picks:
        lines.append(f"- {s.credit_line()}")
    nc = [s for s in picks if s.licence.noncommercial]
    sa = [s for s in picks if s.licence.sharealike]
    if nc or sa:
        lines += ["", "## Licence conditions", ""]
        if nc:
            lines.append("- Contains NonCommercial (NC) material: this work may not be used commercially.")
        if sa:
            lines.append("- Contains ShareAlike (SA) material: this work must be released under the same licence.")
    out = Path(a.out)
    out.write_text("\n".join(lines) + "\n")
    out.with_suffix(".json").write_text(json.dumps([dc.asdict(s) for s in picks], indent=2))
    print(f"wrote {out} and {out.with_suffix('.json')}")
    for s in warn:
        L = s.licence
        why = ", ".join(w for w, f in (("NonCommercial", L.noncommercial), ("ShareAlike", L.sharealike),
                                       ("NoDerivatives", L.noderivs), ("unknown licence", not L.known)) if f)
        print(f"WARNING [{L.severity}] {s.title!r} by {s.author}: {L.id} — {why}", file=sys.stderr)
    if not warn:
        print("no export warnings (attribution-only or public domain)", file=sys.stderr)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = p.add_subparsers(dest="cmd", required=True)
    s = sp.add_parser("search"); s.add_argument("query"); s.add_argument("-n", type=int, default=6)
    s.add_argument("--commercial", action="store_true", help="only licences allowing commercial use + modification")
    s.add_argument("--music", action="store_true", help="also search Jamendo songs via Openverse")
    s.add_argument("--sources", default="freesound,openverse"); s.set_defaults(f=cmd_search)
    f = sp.add_parser("fetch"); f.add_argument("items", type=int, nargs="+"); f.set_defaults(f=cmd_fetch)
    c = sp.add_parser("credits"); c.add_argument("items", type=int, nargs="+")
    c.add_argument("--out", default=str(STATE / "CREDITS.md")); c.add_argument("--title", default="Untitled")
    c.set_defaults(f=cmd_credits)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
