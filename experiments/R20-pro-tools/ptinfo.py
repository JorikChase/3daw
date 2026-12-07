#!/usr/bin/env python3
"""R20 prototype: read Pro Tools "Export Session Info as Text" (File > Export > Session Info as Text).

Clean-room (D2/D25): this reads only the plain text file that Pro Tools writes for the user, whose
layout is visible in the file itself and described in Avid's Reference Guide. Nothing of Pro Tools
or of the encrypted .ptx session is inspected.

What it produces: a JSON "interchange sketch" in 3DAW terms (tracks -> clips, markers, plug-in
names, media files), with every time converted to session samples where the text allows it.

    python3 -I ptinfo.py SESSION.txt            # JSON to stdout
    python3 -I ptinfo.py --summary SESSION.txt  # one line per track

Format notes (see docs/research/R20-pro-tools.md §6.3):
  * header "KEY:<tab>value" lines (SESSION NAME, SAMPLE RATE, BIT DEPTH, SESSION START TIMECODE,
    TIMECODE FORMAT, # OF AUDIO TRACKS, ...);
  * sections titled in letter-spaced capitals, e.g. "T R A C K  L I S T I N G" (two spaces between
    words);
  * tables are tab-separated with space padding inside each cell;
  * the time column format is whatever the user picked in the export dialog: Timecode, Min:Sec,
    Samples, Bars|Beats or Feet+Frames. Bars|Beats cannot be turned into samples without the
    tempo map, which the text does not carry (gap; MIDI export carries it).
Files are usually written as UTF-8 in recent versions, Mac Roman / Latin-1 in old ones; we try
UTF-8 first, then UTF-16 (BOM), then Latin-1.
"""
from __future__ import annotations

import json
import re
import sys
from dataclasses import dataclass, field, asdict

# --------------------------------------------------------------------------- decoding


def read_text(path: str) -> str:
    raw = open(path, "rb").read()
    if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
        return raw.decode("utf-16")
    try:
        return raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        return raw.decode("latin-1")


# --------------------------------------------------------------------------- times

TC_RATES = {  # TIMECODE FORMAT text -> (nominal fps, real fps, drop frame)
    "23.976": (24, 24000 / 1001, False),
    "24": (24, 24.0, False),
    "25": (25, 25.0, False),
    "29.97 drop": (30, 30000 / 1001, True),
    "29.97": (30, 30000 / 1001, False),
    "30 drop": (30, 30.0, True),
    "30": (30, 30.0, False),
    "47.952": (48, 48000 / 1001, False),
    "48": (48, 48.0, False),
    "50": (50, 50.0, False),
    "59.94 drop": (60, 60000 / 1001, True),
    "59.94": (60, 60000 / 1001, False),
    "60": (60, 60.0, False),
    "100": (100, 100.0, False),
    "119.88": (120, 120000 / 1001, False),
    "120": (120, 120.0, False),
}


def tc_rate(fmt: str):
    f = fmt.lower().replace("frame", "").replace("fps", "").replace("non-drop", "").strip()
    drop = "drop" in f
    f = f.replace("drop", "").strip()
    key = f + (" drop" if drop else "")
    return TC_RATES.get(key) or TC_RATES.get(f)


def tc_to_frames(tc: str, nominal: int, drop: bool) -> float:
    """HH:MM:SS:FF (';' before FF = drop frame), optional .sub-frames (1/100 frame)."""
    m = re.fullmatch(r"\s*(-)?(\d+):(\d+):(\d+)[:;.](\d+)(?:\.(\d+))?\s*", tc)
    if not m:
        raise ValueError(f"not timecode: {tc!r}")
    neg, hh, mm, ss, ff, sub = m.groups()
    hh, mm, ss, ff = int(hh), int(mm), int(ss), int(ff)
    frames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
    if drop:  # SMPTE drop-frame: skip 2 (4 at 59.94) frame numbers each minute except every 10th
        d = 2 * nominal // 30
        total_min = hh * 60 + mm
        frames -= d * (total_min - total_min // 10)
    f = float(frames) + (int(sub) / 100.0 if sub else 0.0)
    return -f if neg else f


@dataclass
class TimeCtx:
    sample_rate: float = 48000.0
    tc_format: str = ""
    start_tc: str = "00:00:00:00"

    def to_samples(self, s: str):
        """Return (samples or None, unit). None when the unit needs data the text lacks."""
        s = s.strip()
        if not s:
            return None, "empty"
        if re.fullmatch(r"-?\d+", s):
            return int(s), "samples"
        if "|" in s:  # Bars|Beats: needs the tempo map
            return None, "bars|beats"
        if "+" in s:  # Feet+Frames (35 mm, 16 frames per foot) at the session frame rate
            m = re.fullmatch(r"(-?\d+)\+(\d+)(?:\.(\d+))?", s)
            r = tc_rate(self.tc_format)
            if not m or not r:
                return None, "feet+frames"
            frames = int(m[1]) * 16 + int(m[2])
            return round(frames / r[1] * self.sample_rate), "feet+frames"
        if s.count(":") == 3 or ";" in s:
            r = tc_rate(self.tc_format)
            if not r:
                return None, "timecode"
            nominal, real, drop = r
            fr = tc_to_frames(s, nominal, drop) - tc_to_frames(self.start_tc, nominal, drop)
            return round(fr / real * self.sample_rate), "timecode"
        m = re.fullmatch(r"(-)?(\d+):(\d+(?:\.\d+)?)", s)  # Min:Sec  m:ss.mmm
        if m:
            sec = int(m[2]) * 60 + float(m[3])
            return round((-sec if m[1] else sec) * self.sample_rate), "min:sec"
        return None, "unknown"


# --------------------------------------------------------------------------- model


@dataclass
class ClipEvent:
    channel: int
    event: int
    name: str
    start: str
    end: str
    duration: str
    state: str = ""
    timestamp: str = ""
    start_samples: int | None = None
    end_samples: int | None = None
    muted: bool = False


@dataclass
class Track:
    name: str
    comments: str = ""
    user_delay_samples: int = 0
    state: list[str] = field(default_factory=list)
    plugins: list[str] = field(default_factory=list)
    clips: list[ClipEvent] = field(default_factory=list)


@dataclass
class Marker:
    number: int
    location: str
    time_reference: int | None
    units: str
    name: str
    comments: str = ""
    track: str = ""  # marker ruler / track name in newer versions (if present)
    track_type: str = ""  # "Ruler" | "Track" (PT 2023.12+)
    samples: int | None = None


@dataclass
class Session:
    header: dict[str, str] = field(default_factory=dict)
    files_online: list[dict] = field(default_factory=list)
    files_offline: list[dict] = field(default_factory=list)
    clips_online: list[dict] = field(default_factory=list)
    clips_offline: list[dict] = field(default_factory=list)
    plugins: list[dict] = field(default_factory=list)
    tracks: list[Track] = field(default_factory=list)
    markers: list[Marker] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)


# --------------------------------------------------------------------------- parsing

SECTION_RE = re.compile(r"^(?:[A-Z0-9#&/\-+.] ?)+$")


def section_name(line: str) -> str | None:
    """'T R A C K  L I S T I N G' -> 'TRACK LISTING' (letter-spaced, words split by 2+ spaces)."""
    s = line.strip()
    if len(s) < 5 or "\t" in line or ":" in s:
        return None
    words = re.split(r" {2,}", s)
    if not all(re.fullmatch(r"(?:\S )+\S", w) for w in words):
        return None
    return " ".join(w.replace(" ", "") for w in words)


def cells(line: str) -> list[str]:
    return [c.strip() for c in line.rstrip("\r\n").split("\t")]


def norm_head(h: str) -> str:
    return re.sub(r"\s+", " ", h.strip().upper())


def table_rows(lines: list[str]) -> tuple[list[str], list[list[str]]]:
    """First tabbed line is the header; following tabbed lines are rows."""
    head: list[str] = []
    rows: list[list[str]] = []
    for ln in lines:
        if "\t" not in ln:
            continue
        c = cells(ln)
        if not head:
            head = [norm_head(h) for h in c]
        else:
            rows.append(c)
    return head, rows


def as_dicts(lines: list[str]) -> list[dict]:
    head, rows = table_rows(lines)
    out = []
    for r in rows:
        d = {head[i] if i < len(head) else f"COL{i}": v for i, v in enumerate(r)}
        d = {k: v for k, v in d.items() if k}
        if any(d.values()):
            out.append(d)
    return out


def parse(text: str) -> Session:
    s = Session()
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")

    # split into (section, lines); the part before the first section is the header
    sections: list[tuple[str, list[str]]] = [("HEADER", [])]
    for ln in lines:
        name = section_name(ln)
        if name:
            sections.append((name, []))
        else:
            sections[-1][1].append(ln)

    for ln in sections[0][1]:
        if ":" in ln:
            k, _, v = ln.partition(":")
            if k.strip():
                s.header[k.strip().upper()] = v.strip()

    ctx = TimeCtx(
        sample_rate=float(re.sub(r"[^0-9.]", "", s.header.get("SAMPLE RATE", "48000")) or 48000),
        tc_format=s.header.get("TIMECODE FORMAT", ""),
        start_tc=s.header.get("SESSION START TIMECODE", "00:00:00:00"),
    )

    for name, body in sections[1:]:
        if name in ("FILES IN SESSION", "ONLINE FILES IN SESSION"):
            s.files_online += as_dicts(body)
        elif name == "OFFLINE FILES IN SESSION":
            s.files_offline += as_dicts(body)
        elif name in ("ONLINE CLIPS IN SESSION", "ONLINE REGIONS IN SESSION"):
            s.clips_online += as_dicts(body)
        elif name in ("OFFLINE CLIPS IN SESSION", "OFFLINE REGIONS IN SESSION"):
            s.clips_offline += as_dicts(body)
        elif name == "PLUG-INS LISTING":
            s.plugins += as_dicts(body)
        elif name == "TRACK LISTING":
            s.tracks += parse_tracks(body, ctx, s.warnings)
        elif name == "MARKERS LISTING" or name.endswith("MARKERS LISTING"):
            s.markers += parse_markers(body, ctx, s.warnings)
        else:
            s.warnings.append(f"unknown section {name!r} ({len(body)} lines) kept unread")
    return s


def parse_tracks(body: list[str], ctx: TimeCtx, warn: list[str]) -> list[Track]:
    tracks: list[Track] = []
    head: list[str] = []
    cur: Track | None = None
    for ln in body:
        if not ln.strip():
            continue
        key, sep, val = ln.partition(":")
        k = key.strip().upper()
        if sep and k == "TRACK NAME":
            cur = Track(name=val.strip())
            tracks.append(cur)
            head = []
            continue
        if cur is None:
            continue
        if sep and k in ("COMMENTS", "USER DELAY", "STATE", "PLUG-INS") and not head:
            v = val.strip()
            if k == "COMMENTS":
                cur.comments = v
            elif k == "USER DELAY":
                m = re.search(r"-?\d+", v)
                cur.user_delay_samples = int(m[0]) if m else 0
            elif k == "STATE":
                cur.state = [x for x in re.split(r"\s+", v) if x]
            elif k == "PLUG-INS":
                cur.plugins = [c.strip() for c in val.split("\t") if c.strip()]
            continue
        c = cells(ln)
        if c and norm_head(c[0]) == "CHANNEL":
            head = [norm_head(h) for h in c]
            continue
        if head and len(c) >= 6:
            row = {head[i]: c[i] for i in range(min(len(head), len(c)))}
            ev = ClipEvent(
                channel=int(row.get("CHANNEL", "1") or 1),
                event=int(row.get("EVENT", "0") or 0),
                name=row.get("CLIP NAME", row.get("REGION NAME", "")),
                start=row.get("START TIME", ""),
                end=row.get("END TIME", ""),
                duration=row.get("DURATION", ""),
                timestamp=row.get("TIMESTAMP", ""),
                state=row.get("STATE", ""),
            )
            ev.start_samples, unit = ctx.to_samples(ev.start)
            ev.end_samples, _ = ctx.to_samples(ev.end)
            ev.muted = ev.state.lower() == "muted"
            if ev.start_samples is None and unit not in ("empty",):
                msg = f"times in {unit} need data the text does not carry (tempo map / frame rate)"
                if msg not in warn:
                    warn.append(msg)
            cur.clips.append(ev)
    return tracks


def parse_markers(body: list[str], ctx: TimeCtx, warn: list[str]) -> list[Marker]:
    out: list[Marker] = []
    for d in as_dicts(body):
        ref = d.get("TIME REFERENCE", "")
        m = Marker(
            number=int(re.sub(r"\D", "", d.get("#", "0")) or 0),
            location=d.get("LOCATION", ""),
            time_reference=int(ref) if re.fullmatch(r"-?\d+", ref or "") else None,
            units=d.get("UNITS", ""),
            name=d.get("NAME", ""),
            comments=d.get("COMMENTS", ""),
            track=d.get("TRACK NAME", d.get("TRACK", "")),
            track_type=d.get("TRACK TYPE", ""),
        )
        # TIME REFERENCE is the absolute position; in Samples units it is exact
        if m.time_reference is not None and m.units.lower().startswith("sample"):
            m.samples = m.time_reference
        else:
            m.samples, _ = ctx.to_samples(m.location)
        out.append(m)
    return out


# --------------------------------------------------------------------------- 3DAW mapping

# Fade Handling "Show Crossfades" writes fades as pseudo-clip rows (observed in public exports).
FADE_ROWS = {"(fade in)": "in", "(fade out)": "out", "(cross fade)": "cross", "(crossfade)": "cross"}


def to_3daw(s: Session) -> dict:
    """What a 3DAW importer could build from this alone (and what it must leave out)."""
    sr = float(re.sub(r"[^0-9.]", "", s.header.get("SAMPLE RATE", "48000")) or 48000)
    tracks = []
    for t in s.tracks:
        by_lane: dict[int, list] = {}
        pending_in = None  # "(fade in)" / "(cross fade)" rows precede the clip they belong to
        for c in t.clips:
            lane = by_lane.setdefault(c.channel, [])
            fade = FADE_ROWS.get(c.name.lower())
            length = (c.end_samples - c.start_samples) if None not in (c.start_samples, c.end_samples) else None
            if fade == "out" and lane:
                lane[-1]["fade_out"] = length
                continue
            if fade == "cross":
                if lane:
                    lane[-1]["xfade_out"] = length  # rendered crossfade: only its span is known
                pending_in = ("xfade_in", length)
                continue
            if fade == "in":
                pending_in = ("fade_in", length)
                continue
            clip = {"name": c.name, "start": c.start_samples, "end": c.end_samples, "mute": c.muted}
            if pending_in:
                clip[pending_in[0]] = pending_in[1]
                pending_in = None
            lane.append(clip)
        tracks.append({
            "name": t.name,
            "inactive": "Inactive" in t.state,
            "hidden": "Hidden" in t.state,
            "mute": "Muted" in t.state,
            "solo": "Solo" in t.state or "Soloed" in t.state,
            "comment": t.comments,
            "delay_samples": t.user_delay_samples,
            "plugin_names": t.plugins,  # names only: no state, no order guarantee beyond text
            "channels": len(by_lane),
            "clips_by_channel": by_lane,
        })
    return {
        "source": "Pro Tools Session Info as Text",
        "sample_rate": sr,
        "tracks": tracks,
        # PT 2023.12+: TRACK NAME = marker ruler name ("Markers", "Markers 2"...) or the track that
        # holds a track marker; TRACK TYPE = Ruler | Track.
        "markers": [{"name": m.name, "samples": m.samples, "comment": m.comments, "ruler": m.track,
                     "on_track": m.track_type.lower() == "track"}
                    for m in s.markers],
        "media": [f.get("FILENAME", "") for f in s.files_online],
        "missing_media": [f.get("FILENAME", "") for f in s.files_offline],
        "not_in_text": [
            "clip source offsets (which part of the file a clip plays)",
            "fade/crossfade shapes (only spans, when exported with Show Crossfades)",
            "clip gain, volume/pan and plug-in automation",
            "plug-in parameters, insert slot order, sends, I/O and bus routing, VCAs, groups",
            "tempo/meter map (Bars|Beats times cannot be resolved)",
            "playlists other than the active one, comp lanes",
        ],
        "warnings": s.warnings,
    }


def main(argv: list[str]) -> int:
    summary = "--summary" in argv
    paths = [a for a in argv if not a.startswith("--")]
    if not paths:
        print(__doc__)
        return 2
    s = parse(read_text(paths[0]))
    if summary:
        h = s.header
        print(f"{h.get('SESSION NAME','?')}  {h.get('SAMPLE RATE','?')} Hz  {h.get('TIMECODE FORMAT','')}")
        for t in s.tracks:
            ch = len({c.channel for c in t.clips})
            print(f"  {t.name:<24} {len(t.clips):>4} clips  {ch} ch  plug-ins: {', '.join(t.plugins) or '-'}")
        print(f"  markers: {len(s.markers)}  files: {len(s.files_online)} online, {len(s.files_offline)} offline")
        for w in s.warnings:
            print("  warning:", w)
    else:
        json.dump({"parsed": asdict(s), "3daw": to_3daw(s)}, sys.stdout, indent=1, ensure_ascii=False)
        print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
