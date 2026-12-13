#!/usr/bin/env python3
"""D171: the one-icon-language contact sheet -> docs/showcase/icons/.

Every icon 3DAW draws (docs/showcase/icons/inventory.md), the current drawing (redrawn from the
code it is drawn with) and 2–3 candidates in the proposed language, authored here as SVG on the
16 pt grid. Nothing is downloaded and no icon pack is used. Writes:

    docs/showcase/icons/contact-sheet.svg   every icon, numbered, current | A | B | C
    docs/showcase/icons/logo.svg            three app-logo candidates at 128 / 32 / 16 pt
    docs/showcase/icons/language.svg        the grid, keylines and rules

    python3 -I scripts/icon_sheet.py
"""
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "docs", "showcase", "icons")

INK = "#ececec"       # icon colour on the dark tile (currentColor)
TILE = "#1f1f1f"
CUR = "#a3a6a9"       # the current drawings, in Classic's text.secondary
SW = 1.5              # the language's one stroke


# ---------------------------------------------------------------- the language's pieces (16 pt grid)

def L(x1, y1, x2, y2):
    return f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}"/>'


def P(d):
    return f'<path d="{d}"/>'


def F(d):
    return f'<path d="{d}" fill="currentColor" stroke="currentColor" stroke-width="{SW}" stroke-linejoin="round"/>'


def C(cx, cy, r):
    return f'<circle cx="{cx}" cy="{cy}" r="{r}"/>'


def D(cx, cy, r):
    return f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="currentColor" stroke="none"/>'


def R(x, y, w, h, r=1.5):
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}"/>'


def B(x, y, w, h, r=1.5):
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="currentColor" stroke="none"/>'


def E(cx, cy, rx, ry):
    return f'<ellipse cx="{cx}" cy="{cy}" rx="{rx}" ry="{ry}"/>'


def K(x, y, w, h, r=1.5):
    """A knock-out (the tile colour) for a detail drawn over a filled shape."""
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{TILE}" stroke="none"/>'


def T(s, size=9, x=8, y=11.2, weight=600):
    s = s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return f'<text x="{x}" y="{y}" font-size="{size}" font-weight="{weight}" text-anchor="middle" fill="currentColor" stroke="none" font-family="Inter, Helvetica, Arial, sans-serif">{s}</text>'


# current drawings use plain fills (the code's rect / triangle / disc) or text
def cF(d):
    return f'<path d="{d}" fill="currentColor" stroke="none"/>'


def cR(x, y, w, h, r=0):
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="currentColor" stroke="none"/>'


def blank(note="blank today"):
    return f'<rect x="1.5" y="1.5" width="13" height="13" rx="1" fill="none" stroke="#ff5c5c" stroke-width="0.6" stroke-dasharray="1.5 1"/><text x="8" y="9.5" font-size="3.2" text-anchor="middle" fill="#ff8a8a" stroke="none" font-family="Helvetica">{note}</text>'


def tri_r(x, y, w, h):
    return cF(f"M{x} {y}L{x + w} {y + h / 2}L{x} {y + h}Z")


SPEAKER = "M2.5 6h2.5L8.5 3v10L5 10H2.5Z"
STAR = "M8 2.2l1.75 3.6 3.95.55-2.85 2.8.7 3.95L8 11.25 4.45 13.1l.7-3.95L2.3 6.35l3.95-.55Z"
BUBBLE = "M2.5 3.5h11v8h-6.5l-3 2.5v-2.5h-1.5Z"
FOLDER = "M2 4.5c0-.55.45-1 1-1h3.5l1.5 1.5h5c.55 0 1 .45 1 1V12c0 .55-.45 1-1 1H3c-.55 0-1-.45-1-1Z"

# (number, id, meaning, where, current, [A, B, C], note)
ICONS = []


def icon(i_id, meaning, where, current, cands, note=""):
    ICONS.append((i_id, meaning, where, current, cands, note))


def group(name):
    ICONS.append(("#", name))


# ---------------------------------------------------------------- transport
group("Transport and control bar")
icon("play", "play", "view.zig:2752, live_ui.zig:389", tri_r(3, 2, 10, 12),
     [F("M4.5 3.25L12.75 8 4.5 12.75Z"), P("M4.5 3.25L12.75 8 4.5 12.75Z"), C(8, 8, 6.25) + F("M6.75 5.5L10.75 8 6.75 10.5Z")],
     "Transport glyphs are the one place the language fills: media symbols read solid.")
icon("stop", "stop", "view.zig:2755, live_ui.zig:392", cR(3, 3, 10, 10, 1),
     [B(3.5, 3.5, 9, 9, 1.5), R(3.75, 3.75, 8.5, 8.5), C(8, 8, 6.25) + B(5.75, 5.75, 4.5, 4.5, 1)])
icon("record", "record (Live bar draws it grey, Classic red)", "view.zig:2758, live_ui.zig:395", f'<circle cx="8" cy="8" r="6" fill="currentColor"/>',
     [D(8, 8, 5), C(8, 8, 5.5) + D(8, 8, 2.75), C(8, 8, 5)])
icon("session-rec", "session record", "live_ui.zig:412", f'<circle cx="8" cy="8" r="4.25" fill="none" stroke="currentColor" stroke-width="1.5"/>',
     [C(8, 8, 5) + D(8, 8, 2), R(2.5, 2.5, 11, 11, 2) + D(8, 8, 3), C(8, 8, 5) + L(2, 8, 4, 8) + L(12, 8, 14, 8)])
icon("loop", "loop (Classic: the word LOOP)", "live_ui.zig:468, view.zig:2760", T("LOOP", 4.6, y=9.6),
     [P("M3 10.5V7.5a3 3 0 0 1 3-3h6.5 M10.5 2.5l2 2-2 2 M13 5.5v3a3 3 0 0 1-3 3H3.5 M5.5 9.5l-2 2 2 2"),
      P("M13 8a5 5 0 1 1-1.46-3.54 M12.5 2v3h-3"),
      P("M5.5 3.5H3v9h2.5 M10.5 3.5H13v9h-2.5") + L(6, 8, 10, 8)])
icon("metronome", "metronome", "live_ui.zig:360", f'<circle cx="4.5" cy="8" r="3" fill="currentColor"/><circle cx="11.5" cy="8" r="3" fill="currentColor"/>',
     [P("M4 13.5L6.5 2.5h3L12 13.5Z") + L(8, 10.5, 11.5, 4.5),
      D(4.5, 8, 2.25) + C(11.5, 8, 2.25),
      L(3, 13.5, 13, 13.5) + L(8, 13.5, 11.5, 3) + D(10.4, 6.3, 1.6)])
icon("follow", "follow playhead", "live_ui.zig:443", cR(2, 7, 7, 1.5) + tri_r(8, 4, 5, 8) + cR(13.5, 7.25, 1.5, 1.5, .75),
     [L(3, 3, 3, 13) + P("M6 8h7 M10 5l3 3-3 3"), L(5, 2.5, 5, 13.5) + F("M8.5 5.5L12.5 8 8.5 10.5Z"), P("M3.5 4l4 4-4 4 M8.5 4l4 4-4 4")])
icon("auto-arm", "automation arm (Classic: the word AUTO)", "live_ui.zig:450, view.zig:2775",
     '<polyline points="2,12 6,5 10,10 14,4" fill="none" stroke="currentColor" stroke-width="1.4"/>' + D(6, 5, 1.5) + D(10, 10, 1.5),
     [P("M2 12.5L6 5.5l4 4.5 4-6.5") + D(6, 5.5, 1.6) + D(10, 10, 1.6),
      P("M2 13l3.5-5.5 3 3.5 2-2.5") + D(12.25, 4.25, 2.25),
      P("M2 12.5L6 5.5l4 4.5 4-6.5") + B(4.5, 4, 3, 3, .75) + B(8.5, 8.5, 3, 3, .75)])
icon("capture", "capture MIDI", "view.zig:630", "".join(f'<circle cx="{8 + 4.5 * c:.2f}" cy="{8 + 4.5 * s:.2f}" r="1" fill="currentColor"/>' for c, s in ((1, 0), (.5, .87), (-.5, .87), (-1, 0), (-.5, -.87), (.5, -.87))) + '<circle cx="8" cy="8" r="1.5" fill="currentColor"/>',
     [P("M8 2.5v6.5 M5 6.5l3 3 3-3 M3 10.5v3h10v-3"),
      "".join(D(round(8 + 4.75 * c, 2), round(8 + 4.75 * s, 2), 1.1) for c, s in ((1, 0), (.5, .87), (-.5, .87), (-1, 0), (-.5, -.87), (.5, -.87))) + D(8, 8, 1.75),
      R(2.5, 4, 11, 8) + D(8, 8, 1.75)])
icon("punch-in", "punch in (punch out mirrors it)", "view.zig:621", cR(9, 3, 1.5, 10) + cR(4, 7.25, 5, 1.5),
     [L(10, 2.5, 10, 13.5) + P("M2.5 8h4.5 M5 5.5L7.5 8 5 10.5"), P("M11 3H8.5v10H11") + L(2.5, 8, 6, 8), L(10, 2.5, 10, 13.5) + F("M3 5.5L7 8 3 10.5Z")])
icon("back-to-arr", "back to arrangement", "live_ui.zig:461", cR(3, 7.25, 10, 1.5) + '<polyline points="7,4 3,8 7,12" fill="none" stroke="currentColor" stroke-width="1.5"/>',
     [P("M13 8H3.5 M7 4.5L3.5 8 7 11.5"), P("M12.5 3v4a2 2 0 0 1-2 2H4 M7 6L4 9l3 3"), L(7, 4, 13.5, 4) + L(7, 8, 13.5, 8) + L(7, 12, 13.5, 12) + P("M4.5 5.5L2.5 8l2 2.5")])
icon("tap", "tap tempo (the word TAP)", "view.zig:2772", T("TAP", 5.4, y=10),
     [D(8, 11.5, 2.25) + P("M4.5 6.5a5 5 0 0 1 7 0 M2.5 4.25a8 8 0 0 1 11 0"), L(3, 3, 9, 9) + L(2.5, 13.5, 13.5, 13.5), T("TAP", 5.5, y=10.2, weight=700)])
icon("link", "Ableton Link (the word Link)", "live_ui.zig:345", T("Link", 5.4, y=10),
     [C(5.75, 8, 3.5) + C(10.25, 8, 3.5), R(1.5, 5.5, 7.5, 5, 2.5) + R(7, 5.5, 7.5, 5, 2.5), D(3, 8, 1.6) + D(13, 8, 1.6) + D(8, 4, 1.6) + L(3, 8, 8, 4) + L(8, 4, 13, 8)])
icon("key", "scale awareness (ASCII b#)", "live_ui.zig:375", T("b#", 7, y=10.5),
     [P("M6.5 2.5l-1 11 M10.5 2.5l-1 11 M3.5 6h9.5 M3 10h9.5"), R(2.5, 3, 11, 10) + L(6.2, 3, 6.2, 9) + L(9.8, 3, 9.8, 9), P("M5.5 2v11.5 M5.5 13.5c3.5 0 6-2 6-4 0-1.75-2.25-3-6-.5")])
icon("overdub", "session overdub (+)", "live_ui.zig:397", T("+", 10, y=11.5),
     [C(8, 8, 5) + L(8, 5.5, 8, 10.5) + L(5.5, 8, 10.5, 8), D(8, 8, 2.5) + P("M2.5 8a5.5 5.5 0 0 1 11 0"), P("M3 11.5l3-6 3 4 3-5") + L(11, 12.5, 14, 12.5) + L(12.5, 11, 12.5, 14)])

# ---------------------------------------------------------------- track
group("Track header and mixer")
icon("mute", "mute (letter M; Live layout: track number)", "view.zig:3032, live_hdr_ui.zig:415", T("M", 9),
     [P(SPEAKER) + L(11, 6, 14, 10) + L(14, 6, 11, 10), R(1.5, 2, 13, 12, 2) + T("M", 8, y=10.8), R(1.5, 2, 13, 12, 2) + T("1", 8, y=10.8)],
     "B / C keep Live's letter and number keys, but drawn as keys of the language (13 × 12, r2, 1.5 rim) instead of loose letters.")
icon("solo", "solo (letter S)", "view.zig:3040", T("S", 9),
     [P("M3 11V8a5 5 0 0 1 10 0v3") + B(2, 9.5, 3, 4.5, 1) + B(11, 9.5, 3, 4.5, 1), R(1.5, 2, 13, 12, 2) + T("S", 8, y=10.8), C(8, 8, 5.5) + D(8, 8, 2)])
icon("arm", "arm (letter R / 7 pt dot)", "view.zig:3046, live_hdr_ui.zig:422", '<circle cx="8" cy="8" r="3.5" fill="currentColor"/>',
     [D(8, 8, 3.75), C(8, 8, 5) + D(8, 8, 2.25), R(1.5, 2, 13, 12, 2) + D(8, 8, 2.75)])
icon("fold", "fold / disclosure (five variants today)", "live_hdr_ui.zig:378 + 4 more", f'<circle cx="8" cy="8" r="6" fill="currentColor" opacity=".25"/>' + tri_r(6.5, 5, 4.5, 6),
     [P("M6 4l4 4-4 4"), F("M6.25 4.75L10.25 8 6.25 11.25Z"), R(3, 3, 10, 10) + L(5.5, 8, 10.5, 8) + L(8, 5.5, 8, 10.5)],
     "Open = the same glyph turned 90° (needs a rotated triangle or chevron primitive; today's triangle only points right).")
icon("automation", "show automation (letter A)", "automation_ui.zig:241", T("A", 9),
     [P("M2 12.5L6 5.5l4 4.5 4-6.5"), R(1.5, 2, 13, 12, 2) + P("M4 10.5l2.5-4 2.5 3 3-4"), L(2.5, 13.5, 13.5, 13.5) + P("M2.5 10L7 4l6.5 6")])
icon("takes", "take lanes (letter T)", "takes_ui.zig:66", T("T", 9),
     [L(2.5, 4, 13.5, 4) + L(2.5, 8, 13.5, 8) + L(2.5, 12, 9, 12), R(2.5, 2.5, 11, 4.5) + R(2.5, 9, 11, 4.5), R(1.5, 2, 13, 12, 2) + T("T", 8, y=10.8)])
icon("track-menu", "track menu handle", "live_hdr_ui.zig:401", cR(4, 4.5, 8, 1) + cR(4, 7.5, 8, 1) + cR(4, 10.5, 8, 1),
     [L(3.5, 4.5, 12.5, 4.5) + L(3.5, 8, 12.5, 8) + L(3.5, 11.5, 12.5, 11.5), D(8, 3.75, 1.25) + D(8, 8, 1.25) + D(8, 12.25, 1.25), P("M4.5 6.5l3.5 3.5 3.5-3.5")])
icon("device-on", "device on / bypass (8 pt dot)", "devices_ui.zig:465", '<circle cx="8" cy="8" r="4" fill="currentColor"/>',
     [P("M5 4.75a5 5 0 1 0 6 0") + L(8, 2.25, 8, 7.75), D(8, 8, 3.5), B(4.5, 4.5, 7, 7, 1.5)],
     "Off = the outline of the same glyph (B: a ring), never a different drawing.")

# ---------------------------------------------------------------- top bar
group("Top bar")
gear_cur = '<circle cx="8" cy="8" r="5" fill="currentColor"/>' + "".join(f'<rect x="{8 + 6 * c - 1.5:.2f}" y="{8 + 6 * s - 1.5:.2f}" width="3" height="3" rx=".5" fill="currentColor"/>' for c, s in ((1, 0), (.5, .87), (-.5, .87), (-1, 0), (-.5, -.87), (.5, -.87))) + f'<circle cx="8" cy="8" r="2" fill="{TILE}"/>'
gear_a = C(8, 8, 2) + C(8, 8, 4.5) + "".join(L(round(8 + 4.75 * c, 2), round(8 + 4.75 * s, 2), round(8 + 6.5 * c, 2), round(8 + 6.5 * s, 2)) for c, s in ((1, 0), (.71, .71), (0, 1), (-.71, .71), (-1, 0), (-.71, -.71), (0, -1), (.71, -.71)))
icon("settings", "Settings", "presence_ui.zig:220", gear_cur,
     [gear_a, L(2.5, 5, 13.5, 5) + L(2.5, 11, 13.5, 11) + D(10, 5, 2.25) + D(6, 11, 2.25), C(8, 8, 6) + L(8, 8, 8, 3.5) + D(8, 8, 1.25)])
icon("workspace", "workspace / layouts menu", "presence_ui.zig:199", cR(1, 1, 6, 6, 1) + cR(9, 1, 6, 6, 1) + cR(1, 9, 6, 6, 1) + cR(9, 9, 6, 6, 1),
     [R(2.25, 2.25, 4.75, 4.75, 1) + R(9, 2.25, 4.75, 4.75, 1) + R(2.25, 9, 4.75, 4.75, 1) + R(9, 9, 4.75, 4.75, 1),
      R(2, 2.5, 12, 11) + L(6.5, 2.5, 6.5, 13.5) + L(6.5, 8, 14, 8),
      R(2.25, 2.25, 4.75, 4.75, 1) + R(9, 2.25, 4.75, 4.75, 1) + R(2.25, 9, 4.75, 4.75, 1) + B(9, 9, 4.75, 4.75, 1)])
icon("collaborate", "share + join (D103)", "presence_ui.zig:177-182", '<circle cx="5" cy="8" r="4" fill="currentColor"/><circle cx="11" cy="8" r="4" fill="currentColor" opacity=".7"/><circle cx="14" cy="4" r="2" fill="#62d26f"/>',
     [C(6, 5.25, 2.25) + P("M2 13.5a4 4 0 0 1 8 0") + C(11.25, 5, 1.75) + P("M11 9.25a3.5 3.5 0 0 1 3.5 3.5"),
      C(6, 8, 4) + C(10, 8, 4), P("M8 2.5v7.5 M5 5.5l3-3 3 3 M3.5 8.5v5h9v-5")])
icon("help", "help / guides (? button, other thread)", "(transport bar, being added)", T("?", 10, y=11.5),
     [C(8, 8, 6.25) + P("M6 6.25a2 2 0 1 1 2.75 1.85c-.5.2-.75.6-.75 1.15v.5") + D(8, 11.5, .95),
      P("M5.5 5.25a2.5 2.5 0 1 1 3.4 2.35c-.55.2-.9.7-.9 1.3v1.1") + D(8, 13, 1),
      P("M8 4c-2-1.5-4-1.5-5.5-1v10c1.5-.5 3.5-.5 5.5 1 2-1.5 4-1.5 5.5-1V3c-1.5-.5-3.5-.5-5.5 1z M8 4v10")])
icon("update", "update waiting (6 pt dot)", "presence_ui.zig:193", '<circle cx="8" cy="8" r="3" fill="currentColor"/>',
     [P("M8 2.5v8 M4.5 7l3.5 3.5L11.5 7 M3 13.5h10"), P("M13 8a5 5 0 1 1-1.46-3.54 M12.5 2v3h-3") + D(8, 8, 1.5), D(12, 4, 2.5) + R(2.5, 3.5, 9, 10, 1.5)])
icon("chat", "chat (red pill with the count)", "collab_ui.zig:242", '<rect x="1.5" y="4.5" width="13" height="7" rx="3.5" fill="#ff4b4b"/>' + '<text x="8" y="10.2" font-size="5.5" text-anchor="middle" fill="#fff" font-family="Helvetica">3</text>',
     [P(BUBBLE), P(BUBBLE) + D(13, 3.5, 2.5), P("M8 2.5c3.3 0 6 2.2 6 5s-2.7 5-6 5c-.8 0-1.6-.1-2.3-.4L3 13.5l.7-2.6C2.6 10 2 8.8 2 7.5c0-2.8 2.7-5 6-5z")],
     "An unread count rides on the icon as a 5 pt accent badge (B), not a red pill.")

# ---------------------------------------------------------------- generic
group("Generic actions")
icon("close", "close (ASCII x)", "audio_prefs_ui.zig:87, areas_view.zig:1467", T("x", 10, y=11),
     [L(4, 4, 12, 12) + L(12, 4, 4, 12), C(8, 8, 6.25) + L(5.75, 5.75, 10.25, 10.25) + L(10.25, 5.75, 5.75, 10.25), L(5, 5, 11, 11) + L(11, 5, 5, 11)])
icon("remove", "remove lane / take / band (x and ×)", "automation_ui.zig:302, eq_ui.zig:792", T("×", 10, y=11.5),
     [L(5, 5, 11, 11) + L(11, 5, 5, 11), L(3.5, 8, 12.5, 8), R(2.5, 3.5, 11, 11) + L(5.5, 2, 10.5, 2) + L(6.5, 7, 6.5, 11) + L(9.5, 7, 9.5, 11)])
icon("add", "add (+)", "takes_ui.zig:93, devices_ui.zig:913", T("+", 10, y=11.5),
     [L(8, 3, 8, 13) + L(3, 8, 13, 8), C(8, 8, 6.25) + L(8, 5, 8, 11) + L(5, 8, 11, 8), R(2, 2, 12, 12, 2) + L(8, 5, 8, 11) + L(5, 8, 11, 8)])
icon("minus", "subtract (- and −)", "clip_view_ui.zig:863", T("-", 10, y=11),
     [L(3, 8, 13, 8), C(8, 8, 6.25) + L(5, 8, 11, 8), R(2, 2, 12, 12, 2) + L(5, 8, 11, 8)])
icon("back", "previous / back (< « <<)", "live_browser_ui.zig:736", T("<", 10, y=11.5),
     [P("M10 4L6 8l4 4"), P("M13 8H3.5 M7 4.5L3.5 8 7 11.5"), F("M10.5 4.5L5.5 8l5 3.5Z")], "Forward / next mirror it.")
icon("dropdown", "dropdown field (four variants)", "live_ui.zig:306, editors_ui.zig:95", cR(5, 6.5, 6, 1) + cR(6, 7.5, 4, 1) + cR(7, 8.5, 2, 1),
     [P("M4.5 6.25L8 9.75l3.5-3.5"), F("M5 6.5h6L8 10Z"), P("M5 6l3-3 3 3 M5 10l3 3 3-3")])
icon("submenu", "has a submenu", "ctx_menu.zig:1643", tri_r(5.5, 4, 5, 8),
     [P("M6.5 4.5L10 8l-3.5 3.5"), F("M6.5 5L10 8l-3.5 3Z"), P("M5 8h6 M8.5 5.5L11 8l-2.5 2.5")])
icon("check", "checked menu item (6 pt dot)", "ctx_menu.zig:1640", '<circle cx="8" cy="8" r="3" fill="currentColor"/>',
     [P("M3.5 8.5l3 3 6-7"), D(8, 8, 2.25), B(2.5, 2.5, 11, 11, 2) + f'<path d="M5 8.25l2 2 4-4.5" fill="none" stroke="{TILE}" stroke-width="1.5"/>'])
icon("toggle", "a switch ('[x] screenshot' words in Report)", "devtools/report.zig:197", T("[x]", 7, y=10.5),
     [R(1.5, 4.25, 13, 7.5, 3.75) + D(10.75, 8, 2.25), R(2.5, 2.5, 11, 11, 2) + P("M5 8.25l2 2 4-4.5"),
      P("M2.5 5.5h2.5l1.5-2h3l1.5 2h2.5v7.5h-11z") + C(8, 9, 2.25)],
     "A: the language's switch (off = knob left, outline only). C: the screenshot toggle as a camera key that lights when on.")
icon("sort", "sort direction (▲▼, blank today)", "live_browser_ui.zig:935", blank(),
     [P("M5 13V3 M2.5 5.5L5 3l2.5 2.5") + L(9, 5, 13.5, 5) + L(9, 8.5, 12.5, 8.5) + L(9, 12, 11, 12), P("M4.5 9.75L8 6.25l3.5 3.5"), F("M5 9.5h6L8 6Z")])
icon("filter", "browser filter (tapering bars)", "live_browser_ui.zig:748", cR(3, 4, 10, 1.2) + cR(4.5, 7.4, 7, 1.2) + cR(6, 10.8, 4, 1.2),
     [L(2.5, 4, 13.5, 4) + L(4.5, 8, 11.5, 8) + L(6.5, 12, 9.5, 12), P("M2.5 3h11l-4.25 5.5V13l-2.5 1V8.5z"), L(2.5, 5, 13.5, 5) + L(2.5, 11, 13.5, 11) + D(10, 5, 2) + D(6, 11, 2)])
icon("more", "more options (…)", "live_browser_ui.zig:821", T("…", 9, y=10.5),
     [D(3.5, 8, 1.25) + D(8, 8, 1.25) + D(12.5, 8, 1.25), D(8, 3.5, 1.25) + D(8, 8, 1.25) + D(8, 12.5, 1.25), R(1.5, 4.5, 13, 7, 3.5) + D(5, 8, 1) + D(8, 8, 1) + D(11, 8, 1)])
icon("search", "search (none today: a bare field)", "live_browser_ui.zig", blank("none"),
     [C(7, 7, 4.5) + L(10.5, 10.5, 13.5, 13.5), C(6.75, 6.75, 4) + L(9.75, 9.75, 13.5, 13.5) + L(11, 13.5, 13.5, 11), C(8, 7, 4.5) + L(8, 11.5, 8, 14)])
icon("rating", "take rating (★☆, blank today)", "takes_ui.zig:84", blank(),
     [P(STAR), F(STAR), D(3.5, 8, 1.5) + D(8, 8, 1.5) + C(12.5, 8, 1.5)])
icon("warning", "plug-in missing (!)", "devices_ui.zig:471", T("!", 10, y=11.5),
     [P("M8 2.5l6 10.5H2z") + L(8, 6.5, 8, 9.25) + D(8, 11.25, .9), C(8, 8, 6.25) + L(8, 4.75, 8, 8.75) + D(8, 11.1, .9), L(8, 3, 8, 9.5) + D(8, 12.75, 1)])
icon("lock", "lock (L in a box)", "lab_ui.zig:336", '<rect x="1.5" y="1.5" width="13" height="13" rx="3" fill="#ff5c6a"/>' + '<text x="8" y="11" font-size="8" text-anchor="middle" fill="#fff" font-family="Helvetica">L</text>',
     [R(3.5, 7, 9, 7) + P("M5.5 7V5a2.5 2.5 0 0 1 5 0v2"), B(3.5, 7, 9, 7) + P("M5.5 7V5a2.5 2.5 0 0 1 5 0v2"), P("M5.5 2.5h5 M6.5 2.5v4l-2.5 3h8l-2.5-3v-4 M8 9.5v4")])
icon("linked", "linked copies (∞n)", "takes_ui.zig:177", T("∞", 10, y=11),
     [P("M8 8c-1.5-2-2.5-3-4-3a3 3 0 0 0 0 6c1.5 0 2.5-1 4-3s2.5-3 4-3a3 3 0 0 1 0 6c-1.5 0-2.5-1-4-3z"), R(1.5, 5.5, 7.5, 5, 2.5) + R(7, 5.5, 7.5, 5, 2.5), R(2.5, 2.5, 8, 8) + R(5.5, 5.5, 8, 8)])
icon("preview", "browser preview (disc + dot)", "live_browser_ui.zig:918", '<circle cx="8" cy="8" r="7" fill="currentColor" opacity=".35"/><circle cx="8" cy="8" r="3" fill="currentColor"/>',
     [P(SPEAKER) + P("M11 5.5a3.5 3.5 0 0 1 0 5"), P("M3 11V8a5 5 0 0 1 10 0v3") + B(2, 9.5, 3, 4.5, 1) + B(11, 9.5, 3, 4.5, 1), C(8, 8, 6.25) + F("M6.75 5.5L10.75 8 6.75 10.5Z")])

# ---------------------------------------------------------------- browser
group("Browser categories")
icon("cat-all", "all results", "live_browser_ui.zig:947", cR(2, 3, 12, 1.2) + cR(2, 6, 12, 1.2) + cR(2, 9, 12, 1.2) + cR(2, 12, 12, 1.2),
     [L(2.5, 4, 13.5, 4) + L(2.5, 8, 13.5, 8) + L(2.5, 12, 13.5, 12), D(4.5, 4.5, 1.5) + D(11.5, 4.5, 1.5) + D(4.5, 11.5, 1.5) + D(11.5, 11.5, 1.5)])
icon("cat-sounds", "sounds", "live_browser_ui.zig (catIcon)", cR(9, 3, 1.2, 8) + '<circle cx="7" cy="11.5" r="2.5" fill="currentColor"/>',
     [C(6.75, 11.5, 2.25) + L(9, 11.5, 9, 2.75) + P("M9 2.75c1 1.25 3 1.75 3.75 3.5"), P("M1.5 8c1.5-5 3-5 4.5 0s3 5 4.5 0 3-5 4.5 0")])
icon("cat-drums", "drums", "live_browser_ui.zig (catIcon)", '<rect x="2" y="2" width="5" height="5" fill="none" stroke="currentColor"/><rect x="9" y="2" width="5" height="5" fill="none" stroke="currentColor"/><rect x="2" y="9" width="5" height="5" fill="none" stroke="currentColor"/><rect x="9" y="9" width="5" height="5" fill="none" stroke="currentColor"/>',
     [E(8, 5.5, 5.5, 2.25) + P("M2.5 5.5v5c0 1.25 2.5 2.25 5.5 2.25s5.5-1 5.5-2.25v-5"), R(2.25, 2.25, 4.75, 4.75, 1) + B(9, 2.25, 4.75, 4.75, 1) + R(2.25, 9, 4.75, 4.75, 1) + R(9, 9, 4.75, 4.75, 1)])
icon("cat-instruments", "instruments", "live_browser_ui.zig (catIcon)", '<circle cx="8" cy="8" r="6" fill="currentColor" opacity=".25"/>' + cR(7.5, 3, 1, 5),
     [R(2.5, 3, 11, 10) + L(6.2, 3, 6.2, 9) + L(9.8, 3, 9.8, 9), C(8, 8, 5.5) + L(8, 8, 10.75, 4.75)])
icon("cat-audio-fx", "audio effects", "live_browser_ui.zig (catIcon)", cR(3, 6, 1.2, 6) + cR(6, 3, 1.2, 9) + cR(9, 7, 1.2, 5) + cR(12, 4, 1.2, 8),
     [P("M1.5 11c3 0 3-6.5 6.5-6.5s3.5 6.5 6.5 6.5"), L(4, 2.5, 4, 13.5) + L(8, 2.5, 8, 13.5) + L(12, 2.5, 12, 13.5) + D(4, 10, 1.75) + D(8, 5, 1.75) + D(12, 8.5, 1.75)])
icon("cat-midi-fx", "MIDI effects", "live_browser_ui.zig (catIcon)", cR(2, 11, 4, 1.2) + cR(6, 8, 4, 1.2) + cR(10, 5, 4, 1.2),
     [P("M2 12.5h3.5V9H9V5.5h3.5V3"), B(2, 10, 3.5, 2.5, .75) + B(6.25, 6.75, 3.5, 2.5, .75) + B(10.5, 3.5, 3.5, 2.5, .75)])
icon("cat-plugins", "plug-ins", "live_browser_ui.zig (catIcon)", '<rect x="3" y="4" width="10" height="8" fill="none" stroke="currentColor"/>' + cR(1, 6, 2, 1) + cR(13, 9, 2, 1),
     [P("M5.5 2.5v3 M10.5 2.5v3 M3.5 5.5h9v2.5a4.5 4.5 0 0 1-9 0z M8 12.5v1.5"), R(3.5, 3.5, 9, 9) + L(1.5, 6, 3.5, 6) + L(1.5, 10, 3.5, 10) + L(12.5, 8, 14.5, 8)])
icon("cat-clips", "clips", "live_browser_ui.zig (catIcon)", '<rect x="2" y="4" width="12" height="8" fill="none" stroke="currentColor"/>' + tri_r(6, 5.5, 4, 5),
     [R(1.5, 4, 13, 8) + F("M6.75 6.25L9.75 8l-3 1.75Z"), R(1.5, 4, 13, 8) + L(1.5, 6.5, 14.5, 6.5)])
icon("cat-samples", "samples", "live_browser_ui.zig (catIcon)", '<rect x="2" y="3" width="12" height="10" fill="none" stroke="currentColor"/>' + cR(4, 6, 1, 4) + cR(6, 5, 1, 6) + cR(8, 7, 1, 2) + cR(10, 5.5, 1, 5),
     [L(3, 6.5, 3, 9.5) + L(5.5, 4, 5.5, 12) + L(8, 6, 8, 10) + L(10.5, 2.5, 10.5, 13.5) + L(13, 6.5, 13, 9.5), R(1.5, 3, 13, 10) + P("M4 8h1.5l1-2.5 1.5 5 1.5-4 1 1.5H12")])
icon("cat-folder", "folder", "live_browser_ui.zig (catIcon)", '<path d="M2 4h4l1.5 1.5H14V13H2z" fill="none" stroke="currentColor"/>',
     [P(FOLDER), P(FOLDER) + L(2, 6.5, 14, 6.5)])
icon("cat-user", "user library", "live_browser_ui.zig (catIcon)", '<circle cx="8" cy="5" r="2.5" fill="currentColor"/>' + cR(3.5, 9, 9, 5, 2),
     [C(8, 5.5, 2.5) + P("M3 13.5a5 5 0 0 1 10 0"), C(8, 8, 6.25) + C(8, 6.5, 2) + P("M4.5 12.5a4 4 0 0 1 7 0")])
icon("cat-project", "current project", "live_browser_ui.zig (catIcon)", '<path d="M4 2h5l3 3v9H4z" fill="none" stroke="currentColor"/>',
     [P("M4 2.5h5l3 3v8H4z M9 2.5v3h3"), P("M4 2.5h5l3 3v8H4z") + L(6, 8, 10, 8) + L(6, 11, 10, 11)])
icon("cat-packs", "packs", "live_browser_ui.zig (catIcon)", '<rect x="3" y="2" width="10" height="4" fill="none" stroke="currentColor"/><rect x="3" y="6" width="10" height="4" fill="none" stroke="currentColor"/><rect x="3" y="10" width="10" height="4" fill="none" stroke="currentColor"/>',
     [P("M8 2l5.5 3v6L8 14l-5.5-3V5z M2.5 5L8 8l5.5-3 M8 8v6"), R(2.5, 6.5, 11, 7) + L(4, 4.25, 12, 4.25) + L(5.5, 2, 10.5, 2)])


# ---------------------------------------------------------------- sheet rendering

CELL, PAD, LABEL_W = 64, 14, 300
COLS = ["current", "A", "B", "C"]


def glyph(svg_inner, x, y, size, color, current=False):
    k = size / 16
    style = "" if current else f' fill="none" stroke="currentColor" stroke-width="{SW}" stroke-linecap="round" stroke-linejoin="round"'
    return f'<g transform="translate({x} {y}) scale({k})" color="{color}"{style}>{svg_inner}</g>'


def sheet():
    rows = []
    y = 168
    n = 0
    width = max(980, LABEL_W + len(COLS) * (CELL + PAD + 24) + 40)
    body = []
    for it in ICONS:
        if it[0] == "#":
            y += 18
            body.append(f'<text x="24" y="{y}" font-size="15" font-weight="700" fill="#f2f2f2">{it[1]}</text>')
            y += 14
            continue
        n += 1
        i_id, meaning, where, cur, cands, note = it
        h = CELL + 14 + (14 if note else 0)
        body.append(f'<text x="24" y="{y + 22}" font-size="13" font-weight="700" fill="#f2f2f2">I{n:02d} {i_id}</text>')
        body.append(f'<text x="24" y="{y + 40}" font-size="11" fill="#c2c2c2">{esc(meaning)}</text>')
        body.append(f'<text x="24" y="{y + 56}" font-size="10" fill="#8e8e8e">{esc(where)}</text>')
        for c, label in enumerate(COLS):
            x = LABEL_W + c * (CELL + PAD + 24)
            inner = cur if c == 0 else (cands[c - 1] if c - 1 < len(cands) else None)
            if inner is None:
                continue
            body.append(f'<rect x="{x}" y="{y}" width="{CELL}" height="{CELL}" rx="6" fill="{TILE}"/>')
            body.append(glyph(inner, x + 8, y + 8, 48, CUR if c == 0 else INK, current=(c == 0)))
            # actual size, 16 pt, beside the tile
            body.append(f'<rect x="{x + CELL + 4}" y="{y + CELL - 24}" width="22" height="22" rx="3" fill="{TILE}"/>')
            body.append(glyph(inner, x + CELL + 7, y + CELL - 21, 16, CUR if c == 0 else INK, current=(c == 0)))
            body.append(f'<text x="{x + CELL / 2}" y="{y + CELL + 12}" font-size="10" text-anchor="middle" fill="#8e8e8e">{"current" if c == 0 else f"I{n:02d}{label}"}</text>')
        if note:
            body.append(f'<text x="{LABEL_W}" y="{y + CELL + 26}" font-size="10" fill="#a8a8a8">{esc(note)}</text>')
        y += h + 12
    head = [f'<text x="24" y="44" font-size="22" font-weight="800" fill="#ffffff">3DAW icons — one language (D171)</text>',
            f'<text x="24" y="68" font-size="12" fill="#c2c2c2">Each row: the current drawing (grey, redrawn from the code at the place given), then candidates A, B, C</text>',
            f'<text x="24" y="122" font-size="12" fill="#c2c2c2">in the proposed language, each at 3× and at actual size (16 pt), on the default look\'s dark surface.</text>',
            f'<text x="24" y="86" font-size="12" fill="#c2c2c2">Language: 16 pt grid, 1.5 pt live margin; one 1.5 pt stroke, round caps and joins; corners r 1.5; outline by default; solid only for transport glyphs and the "on" state.</text>',
            f'<text x="24" y="104" font-size="12" fill="#c2c2c2">One colour (the control\'s text colour, or the lit key\'s text colour). Answer per icon, e.g. "I03 B, I05 A". Red dashed = blank today (the glyph is missing from the font atlas).</text>',
            ] + [f'<text x="{LABEL_W + c * (CELL + PAD + 24) + CELL / 2}" y="152" font-size="12" font-weight="700" text-anchor="middle" fill="#f2f2f2">{lab}</text>' for c, lab in enumerate(COLS)]
    H = y + 30
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{H}" viewBox="0 0 {width} {H}" font-family="Inter, Helvetica, Arial, sans-serif"><rect width="100%" height="100%" fill="#131313"/>{"".join(head)}{"".join(body)}</svg>\n', n


def esc(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


# ---------------------------------------------------------------- logo

ACC = "#f2a33a"


def logo_1(s):
    """Three signals: three lanes of different length stacked into a '3' (three D, a DAW's lanes)."""
    return (f'<g fill="none" stroke-linecap="round" stroke-width="{10 * s}">'
            f'<line x1="{20 * s}" y1="{30 * s}" x2="{100 * s}" y2="{30 * s}" stroke="#f2f2f2"/>'
            f'<line x1="{44 * s}" y1="{64 * s}" x2="{100 * s}" y2="{64 * s}" stroke="{ACC}"/>'
            f'<line x1="{20 * s}" y1="{98 * s}" x2="{100 * s}" y2="{98 * s}" stroke="#f2f2f2"/></g>'
            f'<line x1="{100 * s}" y1="{30 * s}" x2="{100 * s}" y2="{98 * s}" stroke="#f2f2f2" stroke-width="{10 * s}" stroke-linecap="round"/>')


def logo_2(s):
    """Cube of lanes: an isometric cube (the third dimension) whose top carries three lanes."""
    p = lambda x, y: f"{x * s:.1f},{y * s:.1f}"
    return (f'<polygon points="{p(64, 14)} {p(108, 39)} {p(64, 64)} {p(20, 39)}" fill="#2c2c2c" stroke="#f2f2f2" stroke-width="{6 * s}" stroke-linejoin="round"/>'
            f'<polygon points="{p(20, 39)} {p(64, 64)} {p(64, 114)} {p(20, 89)}" fill="#1f1f1f" stroke="#f2f2f2" stroke-width="{6 * s}" stroke-linejoin="round"/>'
            f'<polygon points="{p(64, 64)} {p(108, 39)} {p(108, 89)} {p(64, 114)}" fill="{ACC}" stroke="#f2f2f2" stroke-width="{6 * s}" stroke-linejoin="round"/>'
            f'<g stroke="#f2f2f2" stroke-width="{4 * s}" stroke-linecap="round"><line x1="{42 * s}" y1="{39 * s}" x2="{64 * s}" y2="{26.5 * s}"/><line x1="{53 * s}" y1="{45.5 * s}" x2="{86 * s}" y2="{26.5 * s}"/><line x1="{64 * s}" y1="{52 * s}" x2="{86 * s}" y2="{39.5 * s}"/></g>')


def logo_3(s):
    """Play in orbit: the play glyph of the language inside a tilted ring (an orbit: 3D, motion)."""
    return (f'<ellipse cx="{64 * s}" cy="{64 * s}" rx="{52 * s}" ry="{22 * s}" fill="none" stroke="{ACC}" stroke-width="{7 * s}" transform="rotate(-24 {64 * s} {64 * s})"/>'
            f'<path d="M{50 * s} {38 * s}L{90 * s} {64 * s}L{50 * s} {90 * s}Z" fill="#f2f2f2" stroke="#f2f2f2" stroke-width="{9 * s}" stroke-linejoin="round"/>'
            f'<circle cx="{108 * s}" cy="{44 * s}" r="{7 * s}" fill="{ACC}"/>')


def logos():
    items = [("L1", "Three signals", "Three lanes stacked into a 3, the middle one lit. A stroke icon at heart: it holds at 16 pt.", logo_1),
             ("L2", "Cube of lanes", "An isometric cube: the third dimension, its top face carrying three lanes; one lit face.", logo_2),
             ("L3", "Play in orbit", "The language's play glyph inside a tilted orbit, a satellite dot: motion and 3D.", logo_3)]
    W, H = 1040, 520
    b = [f'<rect width="100%" height="100%" fill="#131313"/><text x="24" y="44" font-size="22" font-weight="800" fill="#fff">3DAW app logo — 3 candidates (D171)</text>',
         '<text x="24" y="68" font-size="12" fill="#c2c2c2">Each on the dark app tile at 128 pt, then 32 and 16 pt (Dock, favicon), then on a light tile. The orange is 3DAW\'s current accent; it follows the picked palette.</text>']
    for i, (code, name, about, fn) in enumerate(items):
        x = 24 + i * 336
        b.append(f'<rect x="{x}" y="96" width="160" height="160" rx="36" fill="#1b1b1b" stroke="#333" />')
        b.append(f'<g transform="translate({x + 16} 112)">{fn(1)}</g>')
        b.append(f'<rect x="{x + 176}" y="96" width="44" height="44" rx="10" fill="#1b1b1b"/><g transform="translate({x + 182} 102)">{fn(32 / 128)}</g>')
        b.append(f'<rect x="{x + 176}" y="152" width="24" height="24" rx="5" fill="#1b1b1b"/><g transform="translate({x + 180} 156)">{fn(16 / 128)}</g>')
        b.append(f'<rect x="{x + 176}" y="188" width="68" height="68" rx="16" fill="#efefef"/><g transform="translate({x + 182} 194)" style="filter: invert(0)">{fn(56 / 128).replace("#f2f2f2", "#141414").replace("#2c2c2c", "#d6d6d6").replace("#1f1f1f", "#bdbdbd")}</g>')
        b.append(f'<text x="{x}" y="288" font-size="15" font-weight="700" fill="#fff">{code} {name}</text>')
        for k, line in enumerate(wrap(about, 46)):
            b.append(f'<text x="{x}" y="{308 + k * 16}" font-size="11" fill="#c2c2c2">{esc(line)}</text>')
        b.append(f'<text x="{x}" y="{380}" font-size="26" font-weight="800" letter-spacing="3" fill="#f2f2f2">3DAW</text>')
        b.append(f'<g transform="translate({x + 104} 352) scale(.26)">{fn(1)}</g>')
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" font-family="Inter, Helvetica, Arial, sans-serif">{"".join(b)}</svg>\n'


def wrap(s, n):
    out, cur = [], ""
    for w in s.split():
        if len(cur) + len(w) + 1 > n:
            out.append(cur)
            cur = w
        else:
            cur = (cur + " " + w).strip()
    return out + [cur]


def language():
    """The grid, the keylines and the rules, with three icons drawn over the grid."""
    W, H = 1040, 420
    b = ['<rect width="100%" height="100%" fill="#131313"/><text x="24" y="44" font-size="22" font-weight="800" fill="#fff">The icon language (D171)</text>']
    g = []
    num = {it[0]: i + 1 for i, it in enumerate([x for x in ICONS if x[0] != "#"])}
    keys = '<g stroke-width="0.12">' + C(8, 8, 6.25) + R(2.25, 2.25, 11.5, 11.5) + R(3, 1.5, 10, 13) + R(1.5, 3, 13, 10) + '</g>'
    for k, (title, inner) in enumerate((("keylines", keys),
                                        (f"I{num['play']:02d}A play", F("M4.5 3.25L12.75 8 4.5 12.75Z")), (f"I{num['settings']:02d}A settings", gear_a))):
        x = 24 + k * 230
        g.append(f'<rect x="{x}" y="70" width="208" height="208" fill="#1b1b1b"/>')
        for i in range(17):
            col = "#3a3a3a" if i in (0, 16) else ("#2b2b2b" if i % 4 else "#333")
            g.append(f'<line x1="{x + 8 + i * 12}" y1="78" x2="{x + 8 + i * 12}" y2="270" stroke="{col}" stroke-width="1"/>')
            g.append(f'<line x1="{x + 8}" y1="{78 + i * 12}" x2="{x + 200}" y2="{78 + i * 12}" stroke="{col}" stroke-width="1"/>')
        g.append(f'<rect x="{x + 8 + 18}" y="{78 + 18}" width="{13 * 12}" height="{13 * 12}" fill="none" stroke="#ff5c8a" stroke-width="1" stroke-dasharray="4 3"/>')
        g.append(glyph(inner, x + 8, 78, 192, "#4cc2d6" if k == 0 else INK))
        g.append(f'<text x="{x}" y="296" font-size="12" fill="#c2c2c2">{title}</text>')
    rules = ["Grid: 16 × 16 pt; live area 13 × 13 (1.5 pt margin, dashed).",
             "Keylines: circle Ø 12.5, square 11.5, portrait 10 × 13, landscape 13 × 10.",
             "Stroke: one weight, 1.5 pt (1.25 at 12 pt), round caps and joins.",
             "Corners: r 1.5 on boxes, r 2 on keys, full round on pills.",
             "Angles: 0°, 45°, 90°; curves are circular arcs.",
             "Fill: outline by default. Solid only for play / stop / record",
             "and for the on state: on = the same glyph filled or on the lit key.",
             "Colour: one, the control's text colour; never a second hue.",
             "Sizes: 16 pt in bars and headers, 12 pt inline in rows and menus.",
             "Letters stay where Live users expect them (M S R, A B), drawn",
             "as keys of the language: 13 × 12 pt, r 2, 1.5 rim when off.",
             "Drawing: segments, rounded rects, discs, arcs and filled polygons",
             "(phase 2 adds a stroked arc/circle and a rotatable triangle)."]
    for i, r in enumerate(rules):
        g.append(f'<text x="720" y="{88 + i * 22}" font-size="12" fill="#e6e6e6">{esc(r)}</text>')
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" font-family="Inter, Helvetica, Arial, sans-serif">{"".join(b + g)}</svg>\n'


def main():
    os.makedirs(OUT, exist_ok=True)
    s, n = sheet()
    open(os.path.join(OUT, "contact-sheet.svg"), "w").write(s)
    open(os.path.join(OUT, "logo.svg"), "w").write(logos())
    open(os.path.join(OUT, "language.svg"), "w").write(language())
    print(f"{n} icons -> {os.path.relpath(OUT, ROOT)}/contact-sheet.svg, logo.svg, language.svg")


if __name__ == "__main__":
    main()
